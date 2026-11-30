import 'dart:async';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import 'local_stt_model_store.dart';
import 'whisper_api_client.dart';

/// VAD가 분리해 낸 실제 발화 오디오 구간(16kHz 모노 PCM16LE).
class VadSpeechSegment {
  final String source; // 'remote' | 'local'
  final String utteranceId;
  final Uint8List pcm16;
  final bool isPartial;

  const VadSpeechSegment({
    required this.source,
    required this.utteranceId,
    required this.pcm16,
    required this.isPartial,
  });
}

/// 앱 수명 동안 단 1개만 유지되는 네이티브 Sherpa-ONNX(`Silero VAD INT8` + 지연 로드 `SenseVoice 2024-07-17`)
/// 백그라운드 Isolate 싱글톤.
///
/// 통화마다 Isolate를 생성·강제종료(`Isolate.kill`)하면 Android ARM64 `libonnxruntime.so`의
/// 전역 뮤텍스가 교착(deadlock)되어 두 번째 통화부터 12초 타임아웃이 발생하므로,
/// Isolate를 절대 강제종료하지 않고 통화 전환 시 `reset`으로 재사용합니다.
class PersistentSpeechIsolate {
  static const int sampleRate = 16000;
  static final PersistentSpeechIsolate instance = PersistentSpeechIsolate._();
  PersistentSpeechIsolate._();

  SendPort? _workerPort;
  ReceivePort? _receivePort;
  StreamSubscription<dynamic>? _receiveSub;
  Future<SendPort>? _starting;

  void Function(VadSpeechSegment segment)? _segmentListener;
  void Function(Object error)? _errorListener;
  int _localReqSeq = 0;
  final Map<int, Completer<String>> _pendingLocalDecodes = <int, Completer<String>>{};

  Future<void> attachSession({
    required String vadPath,
    required void Function(VadSpeechSegment segment) onSegment,
    void Function(Object error)? onError,
  }) async {
    _segmentListener = onSegment;
    _errorListener = onError;
    final port = await _ensureStarted(vadPath);
    port.send(const <String, Object>{'type': 'reset'});
  }

  void detachSession(void Function(VadSpeechSegment segment) listener) {
    if (identical(_segmentListener, listener)) {
      _segmentListener = null;
      _errorListener = null;
      _workerPort?.send(const <String, Object>{'type': 'reset'});
    }
  }

  void pushPcm16(String source, Uint8List pcmBytes) {
    final port = _workerPort;
    if (port == null || pcmBytes.isEmpty) return;
    port.send(<String, Object>{
      'type': 'pcm',
      'source': source,
      'bytes': TransferableTypedData.fromList([pcmBytes]),
    });
  }

  void flush() {
    _workerPort?.send(const <String, Object>{'type': 'flush'});
  }

  /// Whisper API 실패·오프라인 시 같은 발화 구간을 워커 Isolate의 로컬 한국어 모델로 즉시 전사합니다.
  Future<String> decodeLocally(
    Uint8List pcm16,
    LocalFallbackModelPaths fallbackPaths, {
    Duration timeout = const Duration(seconds: 18),
  }) async {
    final port = _workerPort;
    if (port == null || pcm16.isEmpty) return '';
    final reqId = ++_localReqSeq;
    final completer = Completer<String>();
    _pendingLocalDecodes[reqId] = completer;
    port.send(<String, Object>{
      'type': 'decode_local',
      'reqId': reqId,
      'modelPath': fallbackPaths.modelPath,
      'tokensPath': fallbackPaths.tokensPath,
      'pcm': TransferableTypedData.fromList([pcm16]),
    });
    try {
      return await completer.future.timeout(timeout);
    } on TimeoutException {
      _pendingLocalDecodes.remove(reqId);
      return '';
    }
  }

  Future<SendPort> _ensureStarted(String vadPath) {
    final existing = _workerPort;
    if (existing != null) return Future.value(existing);
    return _starting ??= _spawnWorker(vadPath).whenComplete(() {
      _starting = null;
    });
  }

  Future<SendPort> _spawnWorker(String vadPath) async {
    final receivePort = ReceivePort();
    _receivePort = receivePort;
    final ready = Completer<SendPort>();

    _receiveSub = receivePort.listen((message) {
      if (message is SendPort) {
        if (!ready.isCompleted) ready.complete(message);
        return;
      }
      if (message is! Map) return;
      final type = message['type'];
      if (type == 'error') {
        final err = StateError('${message['message'] ?? '로컬 VAD 초기화 실패'}');
        if (!ready.isCompleted) {
          ready.completeError(err);
        } else {
          _errorListener?.call(err);
        }
        return;
      }
      if (type == 'segment') {
        final listener = _segmentListener;
        if (listener == null) return;
        final ttd = message['pcm'] as TransferableTypedData?;
        if (ttd == null) return;
        final pcm = ttd.materialize().asUint8List();
        if (pcm.isEmpty) return;
        listener(
          VadSpeechSegment(
            source: message['source'] as String? ?? 'remote',
            utteranceId: message['utteranceId'] as String? ?? '',
            pcm16: pcm,
            isPartial: message['isPartial'] == true,
          ),
        );
        return;
      }
      if (type == 'local_result') {
        final reqId = message['reqId'] as int?;
        if (reqId == null) return;
        final errMsg = message['error'] as String?;
        if (errMsg != null && errMsg.isNotEmpty) {
          debugPrint('[PersistentSpeechIsolate] local decode error: $errMsg');
        }
        final completer = _pendingLocalDecodes.remove(reqId);
        if (completer != null && !completer.isCompleted) {
          completer.complete(message['text'] as String? ?? '');
        }
      }
    });

    try {
      await Isolate.spawn(
        _persistentWorkerEntry,
        <String, Object>{
          'replyPort': receivePort.sendPort,
          'vadPath': vadPath,
        },
        debugName: 'FingerBellSpeechWorkerIsolate',
      );
      final port = await ready.future.timeout(const Duration(seconds: 15));
      _workerPort = port;
      return port;
    } catch (_) {
      await _receiveSub?.cancel();
      _receiveSub = null;
      _receivePort?.close();
      _receivePort = null;
      rethrow;
    }
  }
}

class _VadChannelState {
  final String source;
  final sherpa.VoiceActivityDetector vad;
  final List<double> _preRoll = <double>[];
  final List<double> _active = <double>[];
  bool _inSpeech = false;
  int _samplesSincePartial = 0;
  int _utteranceSeq = 0;
  String _currentUtteranceId = '';

  static const int _preRollMaxSamples = 4096; // ~256ms @ 16kHz
  static const int _minFinalSamples = 4800; // ~300ms
  static const int _minPartialSamples = 8000; // ~0.5s (매 단어 단위 빠른 AI+RAG 스크리닝)
  static const int _partialIntervalSamples = 9600; // ~0.6s
  static const int _maxActiveSamples = 16000 * 6; // 6s cap
  static const double _minFinalRms = 0.004;
  static const double _minPartialRms = 0.006;

  _VadChannelState(this.source, this.vad);

  void reset() {
    vad.reset();
    _inSpeech = false;
    _active.clear();
    _preRoll.clear();
    _samplesSincePartial = 0;
    _currentUtteranceId = '';
  }

  void feed(Float32List samples, SendPort replyPort) {
    const win = 512;
    for (var offset = 0; offset < samples.length; offset += win) {
      final end = (offset + win <= samples.length) ? offset + win : samples.length;
      final slice = Float32List.sublistView(samples, offset, end);
      vad.acceptWaveform(slice);

      final detected = vad.isDetected();
      if (detected && !_inSpeech) {
        _inSpeech = true;
        _utteranceSeq += 1;
        _currentUtteranceId = '$source-utt-$_utteranceSeq';
        _active
          ..clear()
          ..addAll(_preRoll);
        _preRoll.clear();
        _samplesSincePartial = 0;
      }

      if (_inSpeech) {
        _active.addAll(slice);
        if (_active.length > _maxActiveSamples) {
          _active.removeRange(0, _active.length - _maxActiveSamples);
        }
        _samplesSincePartial += slice.length;
      } else {
        _preRoll.addAll(slice);
        if (_preRoll.length > _preRollMaxSamples) {
          _preRoll.removeRange(0, _preRoll.length - _preRollMaxSamples);
        }
      }
    }

    final emittedFinal = _drainVadSegments(replyPort);
    if (!emittedFinal &&
        _inSpeech &&
        _active.length >= _minPartialSamples &&
        _samplesSincePartial >= _partialIntervalSamples) {
      _samplesSincePartial = 0;
      _emitIfAudible(
        replyPort: replyPort,
        utteranceId: _currentUtteranceId,
        samples: Float32List.fromList(_active),
        minSamples: _minPartialSamples,
        minRms: _minPartialRms,
        isPartial: true,
      );
    }
  }

  void flush(SendPort replyPort) {
    vad.flush();
    _drainVadSegments(replyPort);
    _inSpeech = false;
    _active.clear();
    _preRoll.clear();
    _samplesSincePartial = 0;
    _currentUtteranceId = '';
  }

  bool _drainVadSegments(SendPort replyPort) {
    var emitted = false;
    while (!vad.isEmpty()) {
      final segment = vad.front();
      vad.pop();
      final uttId = _currentUtteranceId.isNotEmpty
          ? _currentUtteranceId
          : '$source-utt-${++_utteranceSeq}';
      _emitIfAudible(
        replyPort: replyPort,
        utteranceId: uttId,
        samples: segment.samples,
        minSamples: _minFinalSamples,
        minRms: _minFinalRms,
        isPartial: false,
      );
      emitted = true;
      _inSpeech = false;
      _active.clear();
      _samplesSincePartial = 0;
      _currentUtteranceId = '';
    }
    return emitted;
  }

  void _emitIfAudible({
    required SendPort replyPort,
    required String utteranceId,
    required Float32List samples,
    required int minSamples,
    required double minRms,
    required bool isPartial,
  }) {
    if (samples.length < minSamples) return;
    if (_rms(samples) < minRms) return;
    final pcm16 = _float32ToPcm16Le(samples);
    replyPort.send(<String, Object>{
      'type': 'segment',
      'source': source,
      'utteranceId': utteranceId,
      'isPartial': isPartial,
      'pcm': TransferableTypedData.fromList([pcm16]),
    });
  }
}

double _rms(Float32List samples) {
  if (samples.isEmpty) return 0.0;
  var sum = 0.0;
  for (var i = 0; i < samples.length; i++) {
    final v = samples[i];
    sum += v * v;
  }
  return math.sqrt(sum / samples.length);
}

Float32List _pcm16LeToFloat32(Uint8List bytes) {
  final count = bytes.length ~/ 2;
  final data = ByteData.sublistView(bytes);
  final out = Float32List(count);
  for (var i = 0; i < count; i++) {
    out[i] = data.getInt16(i * 2, Endian.little) / 32768.0;
  }
  return out;
}

Uint8List _float32ToPcm16Le(Float32List samples) {
  final out = Uint8List(samples.length * 2);
  final data = ByteData.sublistView(out);
  for (var i = 0; i < samples.length; i++) {
    final scaled = (samples[i] * 32767.0).round().clamp(-32768, 32767);
    data.setInt16(i * 2, scaled, Endian.little);
  }
  return out;
}

void _persistentWorkerEntry(Map<String, Object> init) {
  final replyPort = init['replyPort'] as SendPort;
  final vadPath = init['vadPath'] as String;

  _VadChannelState? remoteChannel;
  _VadChannelState? localChannel;
  sherpa.OfflineRecognizer? fallbackRecognizer;
  String loadedModelPath = '';

  try {
    sherpa.initBindings();
    final vadConfig = sherpa.VadModelConfig(
      sileroVad: sherpa.SileroVadModelConfig(
        model: vadPath,
        threshold: 0.40,
        minSilenceDuration: 0.42,
        minSpeechDuration: 0.25,
        windowSize: 512,
        maxSpeechDuration: 6.0,
      ),
      sampleRate: PersistentSpeechIsolate.sampleRate,
      numThreads: 1,
      debug: false,
    );
    remoteChannel = _VadChannelState(
      'remote',
      sherpa.VoiceActivityDetector(config: vadConfig, bufferSizeInSeconds: 20),
    );
    localChannel = _VadChannelState(
      'local',
      sherpa.VoiceActivityDetector(config: vadConfig, bufferSizeInSeconds: 20),
    );
  } catch (e) {
    replyPort.send(<String, Object>{'type': 'error', 'message': '$e'});
    return;
  }

  final cmdPort = ReceivePort();
  replyPort.send(cmdPort.sendPort);

  cmdPort.listen((message) {
    if (message is! Map) return;
    final type = message['type'];
    if (type == 'pcm') {
      final source = message['source'] as String? ?? 'remote';
      final ttd = message['bytes'] as TransferableTypedData?;
      if (ttd == null) return;
      final samples = _pcm16LeToFloat32(ttd.materialize().asUint8List());
      final channel = source == 'local' ? localChannel! : remoteChannel!;
      channel.feed(samples, replyPort);
    } else if (type == 'flush') {
      remoteChannel?.flush(replyPort);
      localChannel?.flush(replyPort);
    } else if (type == 'reset') {
      remoteChannel?.reset();
      localChannel?.reset();
    } else if (type == 'decode_local') {
      final reqId = message['reqId'] as int? ?? 0;
      final modelPath = message['modelPath'] as String? ?? '';
      final tokensPath = message['tokensPath'] as String? ?? '';
      final ttd = message['pcm'] as TransferableTypedData?;
      var text = '';
      var errText = '';
      try {
        if (ttd != null && modelPath.isNotEmpty && tokensPath.isNotEmpty) {
          if (fallbackRecognizer == null || loadedModelPath != modelPath) {
            fallbackRecognizer?.free();
            fallbackRecognizer = sherpa.OfflineRecognizer(
              sherpa.OfflineRecognizerConfig(
                model: sherpa.OfflineModelConfig(
                  senseVoice: sherpa.OfflineSenseVoiceModelConfig(
                    model: modelPath,
                    language: 'ko',
                    useInverseTextNormalization: true,
                  ),
                  tokens: tokensPath,
                  numThreads: 2,
                  debug: false,
                ),
              ),
            );
            loadedModelPath = modelPath;
          }
          final samples = _pcm16LeToFloat32(ttd.materialize().asUint8List());
          if (samples.length >= 1600) {
            final stream = fallbackRecognizer!.createStream();
            try {
              stream.acceptWaveform(
                samples: samples,
                sampleRate: PersistentSpeechIsolate.sampleRate,
              );
              fallbackRecognizer!.decode(stream);
              final res = fallbackRecognizer!.getResult(stream);
              text = cleanWhisperTranscript(res.text);
            } finally {
              stream.free();
            }
          }
        }
      } catch (e) {
        text = '';
        errText = '$e';
      }
      replyPort.send(<String, Object>{
        'type': 'local_result',
        'reqId': reqId,
        'text': text,
        if (errText.isNotEmpty) 'error': errText,
      });
    }
  });
}
