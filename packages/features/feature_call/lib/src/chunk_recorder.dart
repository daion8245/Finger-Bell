import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:record/record.dart';

typedef AudioChunkCallback = Future<void> Function(String audioBase64, String format);
typedef AudioPcmCallback = void Function(Uint8List pcmBytes);
typedef RecorderFailureCallback = void Function(String message);

const String voiceAnalysisUnavailableText = '음성 분석을 쓸 수 없어요';

/// 분석 대상 통화에서 말하는 쪽 기기의 마이크 소리를 실시간 PCM16LE 스트림(우선) 또는
/// 짧은 WAV 조각(대체)으로 수집해 서버로 보내는 모듈 (기획서 5.3).
///
/// 통화(WebRTC)와 녹음이 마이크를 동시에 쓰지 못해 실패하더라도
/// 통화는 끊기지 않고 화면에 [voiceAnalysisUnavailableText]("음성 분석을 쓸 수 없어요")를 보여 줍니다.
abstract interface class CallChunkRecorder {
  Future<void> start({
    required AudioChunkCallback onChunk,
    required RecorderFailureCallback onFailure,
    AudioPcmCallback? onPcmFrame,
  });

  void setMuted(bool muted);

  Future<void> stop();
}

class RecordChunkRecorder implements CallChunkRecorder {
  /// 실시간 PCM16LE 스트리밍이 불가할 때 대체로 쓰는 짧은 WAV 회전 주기.
  final Duration chunkDuration;

  /// 실시간 PCM16LE 스트림 전송 프레임 크기(기본 16kHz mono 16-bit 기준 100ms = 3200바이트).
  final int pcmFrameBytes;

  final AudioRecorder Function() _createRecorder;
  AudioRecorder? _recorder;
  StreamSubscription<Uint8List>? _pcmSub;
  final BytesBuilder _pcmBuffer = BytesBuilder(copy: false);
  Timer? _timer;
  bool _running = false;
  bool _rotating = false;
  bool _muted = false;
  int _seq = 0;

  RecordChunkRecorder({
    this.chunkDuration = const Duration(milliseconds: 1500),
    this.pcmFrameBytes = 3200,
    AudioRecorder Function()? createRecorder,
  }) : _createRecorder = createRecorder ?? AudioRecorder.new;

  static const _streamConfig = RecordConfig(
    encoder: AudioEncoder.pcm16bits,
    sampleRate: 16000,
    numChannels: 1,
    echoCancel: true,
    noiseSuppress: true,
    audioInterruption: AudioInterruptionMode.none,
    androidConfig: AndroidRecordConfig(manageBluetooth: false),
  );

  static const _wavConfig = RecordConfig(
    encoder: AudioEncoder.wav,
    sampleRate: 16000,
    numChannels: 1,
    echoCancel: true,
    noiseSuppress: true,
    audioInterruption: AudioInterruptionMode.none,
    androidConfig: AndroidRecordConfig(manageBluetooth: false),
  );

  String _nextTempPath() {
    _seq += 1;
    return '${Directory.systemTemp.path}/fb_call_chunk_${DateTime.now().millisecondsSinceEpoch}_$_seq.wav';
  }

  @override
  void setMuted(bool muted) {
    _muted = muted;
    if (muted) {
      _pcmBuffer.clear();
    }
  }

  @override
  Future<void> start({
    required AudioChunkCallback onChunk,
    required RecorderFailureCallback onFailure,
    AudioPcmCallback? onPcmFrame,
  }) async {
    if (_running) return;
    _running = true;
    try {
      final recorder = _createRecorder();
      _recorder = recorder;
      final permitted = await recorder.hasPermission();
      if (!_running) return;
      if (!permitted) {
        await stop();
        onFailure(voiceAnalysisUnavailableText);
        return;
      }

      if (onPcmFrame != null) {
        final startedStream = await _tryStartPcmStream(
          recorder,
          onPcmFrame: onPcmFrame,
          onFailure: onFailure,
        );
        if (startedStream) return;
        if (!_running) return;
      }

      await _startWavChunking(recorder, onChunk: onChunk, onFailure: onFailure);
    } catch (_) {
      final wasRunning = _running;
      await stop();
      if (wasRunning) onFailure(voiceAnalysisUnavailableText);
    }
  }

  Future<bool> _tryStartPcmStream(
    AudioRecorder recorder, {
    required AudioPcmCallback onPcmFrame,
    required RecorderFailureCallback onFailure,
  }) async {
    try {
      final stream = await recorder.startStream(_streamConfig);
      if (!_running) {
        await stop();
        return true;
      }
      _pcmBuffer.clear();
      _pcmSub = stream.listen(
        (chunk) {
          if (!_running || _muted || chunk.isEmpty) return;
          _pcmBuffer.add(chunk);
          if (_pcmBuffer.length < pcmFrameBytes) return;
          final all = _pcmBuffer.takeBytes();
          var offset = 0;
          while (offset + pcmFrameBytes <= all.length) {
            onPcmFrame(Uint8List.sublistView(all, offset, offset + pcmFrameBytes));
            offset += pcmFrameBytes;
          }
          if (offset < all.length) {
            _pcmBuffer.add(Uint8List.sublistView(all, offset));
          }
        },
        onError: (_) async {
          final wasRunning = _running;
          await stop();
          if (wasRunning) onFailure(voiceAnalysisUnavailableText);
        },
        cancelOnError: true,
      );
      return true;
    } on UnsupportedError {
      return false;
    } on NoSuchMethodError {
      return false;
    }
  }

  Future<void> _startWavChunking(
    AudioRecorder recorder, {
    required AudioChunkCallback onChunk,
    required RecorderFailureCallback onFailure,
  }) async {
    await recorder.start(_wavConfig, path: _nextTempPath());
    if (!_running) {
      await stop();
      return;
    }
    _scheduleNext(onChunk: onChunk, onFailure: onFailure);
  }

  void _scheduleNext({
    required AudioChunkCallback onChunk,
    required RecorderFailureCallback onFailure,
  }) {
    _timer?.cancel();
    if (!_running) return;
    _timer = Timer(chunkDuration, () {
      _rotateChunk(onChunk: onChunk, onFailure: onFailure);
    });
  }

  Future<void> _rotateChunk({
    required AudioChunkCallback onChunk,
    required RecorderFailureCallback onFailure,
  }) async {
    if (!_running || _rotating) return;
    _rotating = true;
    String? recordedPath;
    try {
      final recorder = _recorder;
      if (recorder == null) return;
      recordedPath = await recorder.stop();
      if (!_running) {
        _deleteTempFile(recordedPath);
        return;
      }
      await recorder.start(_wavConfig, path: _nextTempPath());
      // 업로드와 서버 판정을 기다리지 않고 다음 회전 타이머를 바로 잡습니다.
      if (_running) {
        _scheduleNext(onChunk: onChunk, onFailure: onFailure);
      }
    } catch (_) {
      _deleteTempFile(recordedPath);
      final wasRunning = _running;
      await stop();
      if (wasRunning) onFailure(voiceAnalysisUnavailableText);
      return;
    } finally {
      _rotating = false;
    }

    if (recordedPath != null && recordedPath.isNotEmpty) {
      if (_muted) {
        _deleteTempFile(recordedPath);
      } else {
        unawaited(_readAndSendChunk(recordedPath, onChunk));
      }
    }
  }

  Future<void> _readAndSendChunk(String recordedPath, AudioChunkCallback onChunk) async {
    try {
      final file = File(recordedPath);
      if (await file.exists()) {
        final bytes = await file.readAsBytes();
        _deleteTempFile(recordedPath);
        if (_running && !_muted && bytes.isNotEmpty) {
          await onChunk(base64Encode(bytes), 'wav');
        }
      }
    } catch (_) {
      _deleteTempFile(recordedPath);
    }
  }

  static void _deleteTempFile(String? path) {
    if (path == null || path.isEmpty) return;
    try {
      final f = File(path);
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  }

  @override
  Future<void> stop() async {
    _running = false;
    _timer?.cancel();
    _timer = null;
    final sub = _pcmSub;
    _pcmSub = null;
    _pcmBuffer.clear();
    if (sub != null) {
      try {
        await sub.cancel();
      } catch (_) {}
    }
    final recorder = _recorder;
    _recorder = null;
    if (recorder != null) {
      try {
        final path = await recorder.stop();
        _deleteTempFile(path);
      } catch (_) {}
      try {
        await recorder.dispose();
      } catch (_) {}
    }
  }
}

class NoopChunkRecorder implements CallChunkRecorder {
  bool started = false;
  bool stopped = false;
  bool muted = false;
  bool streamingEnabled = false;
  final bool simulateFailure;

  NoopChunkRecorder({this.simulateFailure = false});

  @override
  Future<void> start({
    required AudioChunkCallback onChunk,
    required RecorderFailureCallback onFailure,
    AudioPcmCallback? onPcmFrame,
  }) async {
    started = true;
    streamingEnabled = onPcmFrame != null;
    if (simulateFailure) {
      onFailure(voiceAnalysisUnavailableText);
    }
  }

  @override
  void setMuted(bool muted) {
    this.muted = muted;
  }

  @override
  Future<void> stop() async {
    stopped = true;
  }
}
