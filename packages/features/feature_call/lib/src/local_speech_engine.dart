import 'dart:async';

import 'package:flutter/foundation.dart';

import 'local_stt_model_store.dart';
import 'local_vad_worker.dart';
import 'whisper_api_client.dart';

/// 실시간 통화 음성인식 결과 이벤트(Whisper API 우선, 실패·오프라인 시 로컬 SenseVoice 자동 대체).
class LocalSpeechEvent {
  final String source; // 'remote' | 'local'
  final String utteranceId;
  final String text;
  final bool isPartial;

  const LocalSpeechEvent({
    required this.source,
    required this.utteranceId,
    required this.text,
    required this.isPartial,
  });
}

/// 온디바이스 STT/Whisper 전사 출력 텍스트 정리 헬퍼.
String cleanLocalSttText(String raw) => cleanWhisperTranscript(raw);

/// 기존 호출부 호환 별칭.
String cleanLocalSenseVoiceText(String raw) => cleanWhisperTranscript(raw);

typedef FallbackModelResolver = Future<LocalFallbackModelPaths?> Function();
typedef LocalDecodeCallback = Future<String> Function(Uint8List pcm16, LocalFallbackModelPaths paths);

/// 상주 `PersistentSpeechIsolate`(로컬 `Silero VAD INT8` + 지연 로드 `SenseVoice 2024-07-17`)와
/// 클라이언트 직접 `WhisperApiClient`(`openai/whisper-large-v3-turbo`)를 결합한 하이브리드 엔진.
///
/// - 1순위: 클라이언트 기기에서 Whisper Turbo API 직접 호출(우리 백엔드 음성 미처리)
/// - 2순위(자동 대체): API 키 없음·오프라인·타임아웃·HTTP 오류 시 같은 발화 구간을
///   기기 내 공식 `SenseVoice 2024-07-17` 모델로 즉시 전사하고 45초간 로컬 모드로 유지한 뒤 자동 복구 재시도
class LocalSpeechEngine {
  static const int sampleRate = 16000;
  static const Duration apiFailureCooldown = Duration(seconds: 45);

  final _events = StreamController<LocalSpeechEvent>.broadcast();
  final PersistentSpeechIsolate _worker;
  final WhisperApiClient Function(WhisperApiConfig config)? clientFactory;
  final FallbackModelResolver? resolveFallbackModel;
  final LocalDecodeCallback? localDecoder;

  WhisperApiClient? _whisper;
  LocalFallbackModelPaths? _fallbackModel;
  DateTime? _apiBlockedUntil;
  bool _running = false;
  bool _closed = false;

  final Map<String, _ChannelDispatcher> _dispatchers = <String, _ChannelDispatcher>{};

  LocalSpeechEngine({
    PersistentSpeechIsolate? worker,
    this.clientFactory,
    this.resolveFallbackModel,
    this.localDecoder,
  }) : _worker = worker ?? PersistentSpeechIsolate.instance;

  Stream<LocalSpeechEvent> get events => _events.stream;
  bool get isRunning => _running && !_closed;

  Future<void> start(LocalSttRuntimeConfig config) async {
    if (_closed || _running) return;
    _fallbackModel = config.fallbackModel;
    _apiBlockedUntil = null;
    if (config.hasApi) {
      _whisper = (clientFactory ?? WhisperApiClient.new)(config.whisper!);
    }

    await _worker.attachSession(
      vadPath: config.vadPath,
      onSegment: _onVadSegment,
      onError: (err) {
        if (!_closed && !_events.isClosed) {
          _events.addError(err);
        }
      },
    );
    _running = true;
    debugPrint(
      '[LocalSpeechEngine] started (api=${config.hasApi}, fallbackCached=${config.hasFallbackModel})',
    );
  }

  /// 16kHz 모노 PCM16LE 바이트를 상주 VAD 워커의 해당 채널('remote' 또는 'local')로 전달합니다.
  void pushPcm16(String source, Uint8List pcmBytes) {
    if (!_running || _closed || pcmBytes.isEmpty) return;
    _worker.pushPcm16(source, pcmBytes);
  }

  void flush() {
    if (!_running || _closed) return;
    _worker.flush();
  }

  void _onVadSegment(VadSpeechSegment seg) {
    if (!_running || _closed) return;
    debugPrint(
      '[LocalSpeechEngine] VAD segment source=${seg.source} utt=${seg.utteranceId} partial=${seg.isPartial} bytes=${seg.pcm16.length}',
    );
    final dispatcher = _dispatchers.putIfAbsent(
      seg.source,
      () => _ChannelDispatcher(
        source: seg.source,
        transcribe: _transcribeWithFallback,
        onEvent: (event) {
          if (!_closed && !_events.isClosed) {
            _events.add(event);
          }
        },
      ),
    );
    dispatcher.submit(
      utteranceId: seg.utteranceId,
      pcm: seg.pcm16,
      isPartial: seg.isPartial,
    );
  }

  Future<String> _transcribeWithFallback(
    Uint8List pcm, {
    required String prompt,
    required bool isPartial,
  }) async {
    final whisper = _whisper;
    final now = DateTime.now();
    final canTryApi =
        whisper != null && (_apiBlockedUntil == null || now.isAfter(_apiBlockedUntil!));

    if (canTryApi) {
      final res = await whisper.transcribePcm16Result(
        pcm,
        prompt: prompt,
        timeout: isPartial
            ? const Duration(milliseconds: 4500)
            : const Duration(seconds: 6),
      );
      if (res.ok) {
        _apiBlockedUntil = null;
        return res.text;
      }
      _apiBlockedUntil = DateTime.now().add(apiFailureCooldown);
      debugPrint('[LocalSpeechEngine] Whisper API unavailable -> falling back to local model');
    }

    // API 미설정·실패·오프라인 시 로컬 공식 SenseVoice 2024-07-17 모델로 즉시 전사합니다.
    var fb = _fallbackModel;
    if (fb == null && resolveFallbackModel != null) {
      fb = await resolveFallbackModel!();
      _fallbackModel = fb;
    }
    if (fb == null || _closed) return '';
    final decode = localDecoder ?? _worker.decodeLocally;
    return decode(pcm, fb);
  }

  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    _running = false;
    _worker.detachSession(_onVadSegment);
    for (final d in _dispatchers.values) {
      d.dispose();
    }
    _dispatchers.clear();
    _whisper?.close();
    _whisper = null;
    await _events.close();
  }
}

typedef _TranscribeSegmentFn = Future<String> Function(
  Uint8List pcm, {
  required String prompt,
  required bool isPartial,
});

class _ChannelDispatcher {
  final String source;
  final _TranscribeSegmentFn transcribe;
  final void Function(LocalSpeechEvent event) onEvent;

  final Set<String> _finalizedIds = <String>{};
  final List<({String utteranceId, Uint8List pcm})> _finalQueue = [];
  ({String utteranceId, Uint8List pcm})? _pendingPartial;
  bool _drainingFinals = false;
  bool _partialInFlight = false;
  bool _disposed = false;
  String _lastPrompt = '';
  String _lastPartialText = '';

  _ChannelDispatcher({
    required this.source,
    required this.transcribe,
    required this.onEvent,
  });

  void submit({
    required String utteranceId,
    required Uint8List pcm,
    required bool isPartial,
  }) {
    if (_disposed) return;
    if (isPartial) {
      if (_finalizedIds.contains(utteranceId)) return;
      if (_partialInFlight) {
        _pendingPartial = (utteranceId: utteranceId, pcm: pcm);
        return;
      }
      _partialInFlight = true;
      unawaited(_runPartial(utteranceId, pcm));
      return;
    }

    _finalizedIds.add(utteranceId);
    if (_pendingPartial?.utteranceId == utteranceId) {
      _pendingPartial = null;
    }
    if (_finalizedIds.length > 64) {
      _finalizedIds.remove(_finalizedIds.first);
    }
    if (_finalQueue.length >= 4) {
      _finalQueue.removeAt(0);
    }
    _finalQueue.add((utteranceId: utteranceId, pcm: pcm));
    if (!_drainingFinals) {
      _drainingFinals = true;
      unawaited(_drainFinalQueue());
    }
  }

  Future<void> _runPartial(String utteranceId, Uint8List pcm) async {
    var currentId = utteranceId;
    var currentPcm = pcm;
    try {
      while (!_disposed) {
        if (!_finalizedIds.contains(currentId)) {
          final text = await transcribe(currentPcm, prompt: _lastPrompt, isPartial: true);
          if (_disposed) return;
          if (!_finalizedIds.contains(currentId) && text.isNotEmpty && text != _lastPartialText) {
            _lastPartialText = text;
            onEvent(
              LocalSpeechEvent(
                source: source,
                utteranceId: currentId,
                text: text,
                isPartial: true,
              ),
            );
          }
        }
        final next = _pendingPartial;
        _pendingPartial = null;
        if (next == null || _finalizedIds.contains(next.utteranceId)) {
          break;
        }
        currentId = next.utteranceId;
        currentPcm = next.pcm;
      }
    } finally {
      _partialInFlight = false;
    }
  }

  Future<void> _drainFinalQueue() async {
    try {
      while (!_disposed && _finalQueue.isNotEmpty) {
        final item = _finalQueue.removeAt(0);
        final text = await transcribe(item.pcm, prompt: _lastPrompt, isPartial: false);
        if (_disposed) return;
        _lastPartialText = '';
        if (text.isNotEmpty) {
          _lastPrompt = text.length <= 60 ? text : text.substring(text.length - 60);
          onEvent(
            LocalSpeechEvent(
              source: source,
              utteranceId: item.utteranceId,
              text: text,
              isPartial: false,
            ),
          );
        }
      }
    } finally {
      _drainingFinals = false;
    }
  }

  void dispose() {
    _disposed = true;
    _pendingPartial = null;
    _finalQueue.clear();
  }
}
