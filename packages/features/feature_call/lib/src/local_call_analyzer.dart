import 'dart:async';

import 'package:core_api/core_api.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'chunk_recorder.dart';
import 'local_keyword_detector.dart';
import 'local_speech_engine.dart';
import 'local_stt_model_store.dart';

typedef LocalCaptionCallback = void Function(LocalSpeechEvent event);
typedef LocalInspectionCallback = Future<void> Function(ServerInspectionRequest request);
typedef LocalStatusCallback = void Function(String? statusMessage);

/// 통화 중 클라이언트 음성 분석기 인터페이스.
///
/// 우리 백엔드 서버로는 음성을 전혀 보내지 않고 기기 안에서 VAD + Whisper API로 전사한 뒤,
/// 매 단어·발화 변화마다 [onInspectConversation]을 통해 백엔드 1차 AI+RAG(Flash 3.8 low + RAG)와
/// 2차 메인 AI+RAG(GPT-6.2 Sol low + RAG) 정밀 분석을 요청합니다.
abstract interface class CallVoiceAnalyzer {
  Future<void> start({
    required ApiConfig? apiConfig,
    required LocalCaptionCallback onCaption,
    required LocalInspectionCallback onInspectConversation,
    required RecorderFailureCallback onFailure,
    LocalStatusCallback? onStatusChanged,
  });

  void setMuted(bool muted);

  Future<void> stop();
}

/// Android WebRTC 오디오 탭(`WebRtcAudioTap.kt`) + 로컬 `Silero VAD INT8`(212 KB)
/// + 클라이언트 직접 Whisper API(`openai/whisper-large-v3-turbo`)
/// + 매 단어·발화 2단계 AI+RAG 분석 트리거를 결합한 실시간 통화 분석기.
class OnDeviceCallVoiceAnalyzer implements CallVoiceAnalyzer {
  static const _ctrlChannel = MethodChannel('kr.fingersnap.fingerbell/webrtc_audio_tap_ctrl');
  static const _streamChannel = EventChannel('kr.fingersnap.fingerbell/webrtc_audio_tap');

  final LocalSttModelStore _modelStore;
  final LocalInspectionGate _gate;
  final bool includeRemote;
  final bool includeLocal;
  final bool enableInspection;

  LocalSpeechEngine? _engine;
  StreamSubscription<dynamic>? _audioSub;
  StreamSubscription<LocalSpeechEvent>? _speechSub;
  final List<ServerInspectionRequest> _finalInspectionQueue = <ServerInspectionRequest>[];
  ServerInspectionRequest? _pendingPartialInspection;
  bool _inspectionInFlight = false;
  bool _running = false;
  bool _muted = false;

  OnDeviceCallVoiceAnalyzer({
    LocalSttModelStore? modelStore,
    LocalInspectionGate? gate,
    this.includeRemote = true,
    this.includeLocal = true,
    this.enableInspection = true,
  })  : _modelStore = modelStore ?? LocalSttModelStore.instance,
        _gate = gate ?? LocalInspectionGate();

  @override
  Future<void> start({
    required ApiConfig? apiConfig,
    required LocalCaptionCallback onCaption,
    required LocalInspectionCallback onInspectConversation,
    required RecorderFailureCallback onFailure,
    LocalStatusCallback? onStatusChanged,
  }) async {
    if (_running) return;
    _running = true;
    _gate.clear();

    try {
      if (apiConfig == null) {
        throw StateError('API 설정이 없어 음성인식 설정을 불러올 수 없어요.');
      }
      final runtimeConfig = await _modelStore.ensureReady(
        apiConfig,
        onStatus: (msg) {
          if (_running) onStatusChanged?.call(msg);
        },
      );
      if (!_running) return;
      onStatusChanged?.call('음성 분석 준비 중…');

      final engine = LocalSpeechEngine(
        resolveFallbackModel: () async {
          try {
            return await _modelStore.ensureFallbackModelReady(
              apiConfig,
              onStatus: (msg) {
                if (_running) onStatusChanged?.call(msg);
              },
            );
          } finally {
            if (_running) onStatusChanged?.call(null);
          }
        },
      );
      _engine = engine;
      await engine.start(runtimeConfig);
      if (!_running) {
        await engine.dispose();
        return;
      }

      _speechSub = engine.events.listen(
        (event) {
          if (!_running) return;
          onCaption(event);
          if (!enableInspection) return;
          final req = _gate.evaluate(
            speaker: event.source,
            utteranceId: event.utteranceId,
            text: event.text,
            isPartial: event.isPartial,
          );
          if (req != null) {
            _enqueueInspection(req, onInspectConversation);
          }
        },
        onError: (Object err) {
          debugPrint('[LocalVoiceAnalyzer] engine error: $err');
        },
      );

      _audioSub = _streamChannel.receiveBroadcastStream().listen(
        (raw) {
          if (!_running || raw is! Map) return;
          final source = raw['source'] as String? ?? 'remote';
          final pcm = raw['pcm'];
          if (pcm is Uint8List && pcm.isNotEmpty) {
            engine.pushPcm16(source, pcm);
          }
        },
        onError: (Object err) async {
          debugPrint('[LocalVoiceAnalyzer] audio tap error: $err');
          final wasRunning = _running;
          await stop();
          if (wasRunning) onFailure(voiceAnalysisUnavailableText);
        },
      );

      await _ctrlChannel.invokeMethod<bool>('start', <String, Object>{
        'includeRemote': includeRemote,
        'includeLocal': includeLocal,
        'muted': _muted,
      });
      if (!_running) {
        await stop();
        return;
      }
      onStatusChanged?.call(null);
    } catch (e) {
      debugPrint('[LocalVoiceAnalyzer] start failed: $e');
      final wasRunning = _running;
      await stop();
      onStatusChanged?.call(null);
      if (wasRunning) onFailure(voiceAnalysisUnavailableText);
    }
  }

  void _enqueueInspection(
    ServerInspectionRequest req,
    LocalInspectionCallback onInspectConversation,
  ) {
    if (!_running) return;
    if (req.isPartial) {
      // 부분 발화는 최신 단어 상태만 유지해 오래된 중간 요청이 밀리지 않게 합니다.
      _pendingPartialInspection = req;
    } else {
      if (_pendingPartialInspection?.utteranceId == req.utteranceId) {
        _pendingPartialInspection = null;
      }
      if (_finalInspectionQueue.length >= 6) {
        _finalInspectionQueue.removeAt(0);
      }
      _finalInspectionQueue.add(req);
    }
    if (!_inspectionInFlight) {
      _inspectionInFlight = true;
      unawaited(_drainInspections(onInspectConversation));
    }
  }

  Future<void> _drainInspections(LocalInspectionCallback onInspectConversation) async {
    try {
      while (_running) {
        final ServerInspectionRequest next;
        if (_finalInspectionQueue.isNotEmpty) {
          next = _finalInspectionQueue.removeAt(0);
        } else if (_pendingPartialInspection != null) {
          next = _pendingPartialInspection!;
          _pendingPartialInspection = null;
        } else {
          break;
        }
        try {
          await onInspectConversation(next);
        } catch (e) {
          debugPrint('[LocalVoiceAnalyzer] inspection error: ${e.runtimeType}');
        }
      }
    } finally {
      _inspectionInFlight = false;
    }
  }

  @override
  void setMuted(bool muted) {
    _muted = muted;
    if (!_running) return;
    unawaited(
      _ctrlChannel.invokeMethod<bool>('setMuted', <String, Object>{'muted': muted}).catchError((_) => false),
    );
  }

  @override
  Future<void> stop() async {
    _running = false;
    _finalInspectionQueue.clear();
    _pendingPartialInspection = null;
    _gate.clear();
    try {
      await _ctrlChannel.invokeMethod<bool>('stop');
    } catch (_) {}
    final audioSub = _audioSub;
    _audioSub = null;
    await audioSub?.cancel();
    final speechSub = _speechSub;
    _speechSub = null;
    await speechSub?.cancel();
    final engine = _engine;
    _engine = null;
    await engine?.dispose();
  }
}

/// 위젯 테스트 및 비지원 환경용 모의 로컬 음성 분석기.
class NoopCallVoiceAnalyzer implements CallVoiceAnalyzer {
  bool started = false;
  bool stopped = false;
  bool muted = false;
  final bool simulateFailure;
  final bool enableInspection;
  final LocalInspectionGate gate = LocalInspectionGate();

  LocalCaptionCallback? _onCaption;
  LocalInspectionCallback? _onInspect;

  NoopCallVoiceAnalyzer({
    this.simulateFailure = false,
    this.enableInspection = true,
  });

  @override
  Future<void> start({
    required ApiConfig? apiConfig,
    required LocalCaptionCallback onCaption,
    required LocalInspectionCallback onInspectConversation,
    required RecorderFailureCallback onFailure,
    LocalStatusCallback? onStatusChanged,
  }) async {
    started = true;
    _onCaption = onCaption;
    _onInspect = onInspectConversation;
    if (simulateFailure) {
      onFailure(voiceAnalysisUnavailableText);
    }
  }

  /// 테스트에서 로컬 음성인식 결과를 직접 주입해 자막·키워드 트리거 동작을 검증합니다.
  Future<void> emitSpeech(LocalSpeechEvent event) async {
    _onCaption?.call(event);
    if (!enableInspection) return;
    final req = gate.evaluate(
      speaker: event.source,
      utteranceId: event.utteranceId,
      text: event.text,
      isPartial: event.isPartial,
    );
    if (req != null && _onInspect != null) {
      await _onInspect!(req);
    }
  }

  @override
  void setMuted(bool muted) {
    this.muted = muted;
  }

  @override
  Future<void> stop() async {
    stopped = true;
    gate.clear();
  }
}
