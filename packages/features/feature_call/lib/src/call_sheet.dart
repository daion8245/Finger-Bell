import 'dart:async';
import 'dart:math' as math;

import 'package:core_api/core_api.dart';
import 'package:core_family/core_family.dart';
import 'package:core_shell/core_shell.dart';
import 'package:core_ui/core_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import 'call_colors.dart';
import 'chunk_recorder.dart';
import 'local_call_analyzer.dart';
import 'local_keyword_detector.dart';
import 'local_speech_engine.dart';
import 'rtc_session.dart';

/// 휴대폰 통화 화면 시트를 엽니다 (기획서 5.3).
Future<void> openCallSheet(
  BuildContext context, {
  String? localParticipantId,
  required String callerId,
  required String calleeId,
  String? peerPhone,
  String? peerName,
  String? initialCallId,
  RtcPeerSession? rtcSession,
  CallVoiceAnalyzer? voiceAnalyzer,
  CallChunkRecorder? chunkRecorder,
  Duration endedAutoCloseDelay = const Duration(milliseconds: 900),
}) => showFbSheet<void>(
  context,
  builder: (_) => CallSheet(
    localParticipantId: localParticipantId ?? callerId,
    callerId: callerId,
    calleeId: calleeId,
    peerPhone: peerPhone,
    peerName: peerName,
    initialCallId: initialCallId,
    rtcSession: rtcSession,
    voiceAnalyzer: voiceAnalyzer,
    chunkRecorder: chunkRecorder,
    endedAutoCloseDelay: endedAutoCloseDelay,
  ),
);

/// 일반 전화 앱 모양의 발신·수신·통화 중·위험 경고 화면.
class CallSheet extends StatefulWidget {
  final String localParticipantId;
  final String callerId;
  final String calleeId;
  final String? peerPhone;
  final String? peerName;
  final String? initialCallId;
  final RtcPeerSession? rtcSession;
  final CallVoiceAnalyzer? voiceAnalyzer;
  final CallChunkRecorder? chunkRecorder;
  final Duration endedAutoCloseDelay;

  const CallSheet({
    super.key,
    required this.localParticipantId,
    required this.callerId,
    required this.calleeId,
    this.peerPhone,
    this.peerName,
    this.initialCallId,
    this.rtcSession,
    this.voiceAnalyzer,
    this.chunkRecorder,
    this.endedAutoCloseDelay = const Duration(milliseconds: 900),
  });

  @override
  State<CallSheet> createState() => _CallSheetState();
}

class _CallSheetState extends State<CallSheet> {
  late final FamilyCubit _family;
  late final RtcPeerSession _rtc;
  CallVoiceAnalyzer? _voiceAnalyzer;
  CallChunkRecorder? _legacyRecorder;
  final FocusNode _hangupFocus = FocusNode();

  StreamSubscription<FamilyEvent>? _eventSub;
  StreamSubscription<Map<String, dynamic>>? _signalSub;
  Timer? _elapsedTimer;
  Timer? _endedTimer;

  String? _callId;
  bool _starting = false;
  bool _busy = false;
  bool _rtcStarted = false;
  bool _recordingStarted = false;
  bool _serverEnded = false;
  bool _localEnded = false;
  bool _endedScheduled = false;
  bool _muted = false;
  bool _speakerphone = false;
  String? _rtcStatus;
  String? _voiceStatus;
  String? _recordingError;
  bool _warningAnnounced = false;
  bool _warningDismissed = false;
  bool _showEndedResult = false;
  String? _eventWarningExplanation;
  List<String> _eventWarningReasons = const [];
  // 실시간 자막: 로컬 온디바이스 STT 결과와 시연 대본 call_caption 이벤트. 화면에만 두고 저장하지 않습니다.
  final List<({String? id, String at, String text, bool partial})> _captions = [];

  @override
  void initState() {
    super.initState();
    _family = context.read<FamilyCubit>();
    _rtc = widget.rtcSession ?? FlutterWebRtcPeerSession();
    final isProtectedLocal = widget.localParticipantId != 'counterpart';
    if (widget.voiceAnalyzer != null) {
      _voiceAnalyzer = widget.voiceAnalyzer;
    } else if (widget.chunkRecorder != null) {
      _legacyRecorder = widget.chunkRecorder;
    } else {
      _voiceAnalyzer = OnDeviceCallVoiceAnalyzer(
        includeRemote: true,
        includeLocal: isProtectedLocal,
        enableInspection: isProtectedLocal,
      );
    }
    _callId = widget.initialCallId;

    _eventSub = _family.events.listen(_onFamilyEvent);
    _signalSub = _family.rtcSignals.listen(_rtc.onSignal);

    if (_callId == null) {
      _initiateCall();
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final existing = _family.state.snapshot?.callOrNull(_callId);
        if (existing != null) {
          _syncCallRuntime(existing);
        } else {
          _scheduleEndedAutoClose();
        }
      });
    }
  }

  @override
  void dispose() {
    _elapsedTimer?.cancel();
    _endedTimer?.cancel();
    _eventSub?.cancel();
    _signalSub?.cancel();
    unawaited(_voiceAnalyzer?.stop());
    unawaited(_legacyRecorder?.stop());
    _rtc.close();
    final id = _callId;
    if (id != null && !_serverEnded && !_family.isClosed) {
      _serverEnded = true;
      unawaited(
        _family
            .endCall(id)
            .catchError(
              (_) => CallSession(
                id: id,
                callerId: widget.callerId,
                calleeId: widget.calleeId,
                status: CallStatus.ended,
                createdAt: DateTime.now(),
              ),
            ),
      );
    }
    _hangupFocus.dispose();
    super.dispose();
  }

  void _onRtcStateChanged(String statusText) {
    if (!mounted) return;
    setState(() => _rtcStatus = statusText);
  }

  void _stopCallMedia() {
    unawaited(_voiceAnalyzer?.stop());
    unawaited(_legacyRecorder?.stop());
    _rtc.close();
  }

  void _syncElapsedTimer(CallStatus status, DateTime? answeredAt) {
    if (status == CallStatus.active && answeredAt != null) {
      _elapsedTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } else {
      _elapsedTimer?.cancel();
      _elapsedTimer = null;
    }
  }

  void _scheduleEndedAutoClose() {
    if (_endedScheduled) return;
    _endedScheduled = true;
    _elapsedTimer?.cancel();
    _elapsedTimer = null;
    _endedTimer = Timer(widget.endedAutoCloseDelay, () {
      if (mounted) Navigator.of(context).maybePop();
    });
  }

  Future<void> _initiateCall() async {
    setState(() => _starting = true);
    final shell = context.read<ShellCubit>();
    try {
      final session = await _family.startCall(
        callerId: widget.callerId,
        calleeId: widget.calleeId,
        peerPhone: widget.peerPhone,
        peerName: widget.peerName,
      );
      if (!mounted) {
        _serverEnded = true;
        if (!_family.isClosed) {
          unawaited(_family.endCall(session.id).catchError((_) => session));
        }
        return;
      }
      setState(() {
        _callId = session.id;
        _starting = false;
      });
      _syncCallRuntime(session);
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _starting = false;
        _localEnded = true;
      });
      shell.say(e.message);
      _scheduleEndedAutoClose();
    }
  }

  void _upsertCaption({String? id, required String text, bool partial = false}) {
    final clean = text.trim();
    if (clean.isEmpty || !mounted) return;
    final answeredAt = _family.state.snapshot?.callOrNull(_callId)?.answeredAt;
    final at = answeredAt != null ? _formatCallDuration(_family.now().difference(answeredAt)) : '00:00';
    final uttId = (id != null && id.isNotEmpty) ? id : null;
    setState(() {
      if (uttId != null) {
        final existingIdx = _captions.indexWhere((c) => c.id == uttId);
        if (existingIdx >= 0) {
          final prev = _captions[existingIdx];
          _captions[existingIdx] = (id: uttId, at: prev.at, text: clean, partial: partial);
          return;
        }
      }
      _captions.add((id: uttId, at: at, text: clean, partial: partial));
    });
  }

  void _onLocalCaption(LocalSpeechEvent event) {
    if (!mounted) return;
    // 상대방 음성('remote')만 실시간 자막 카드로 표시합니다(내 목소리는 대화 문맥·키워드 검사용으로만 활용).
    if (event.source == 'remote') {
      _upsertCaption(id: event.utteranceId, text: event.text, partial: event.isPartial);
    }
  }

  Future<void> _inspectTriggeredConversation(String callId, ServerInspectionRequest req) async {
    if (!mounted || widget.localParticipantId == 'counterpart') return;
    try {
      final res = await _family.sendCallTranscript(
        callId,
        text: req.text,
        speaker: req.speaker,
        isPartial: req.isPartial,
        conversation: req.conversation,
        matchedKeywords: req.matchedKeywords,
        utteranceId: req.utteranceId,
        emitCaption: false,
      );
      if (!mounted) return;
      if (res.isDanger) {
        final exp = res.explanation.isNotEmpty
            ? res.explanation
            : '기관을 사칭하거나 적금 해지·안전계좌 이체를 요구하는 보이스피싱 의심 통화예요. 지금 바로 통화를 끊으세요.';
        setState(() {
          _eventWarningExplanation = exp;
          if (res.reasons.isNotEmpty) _eventWarningReasons = res.reasons;
        });
        _announceWarningOnce(exp, callId: callId);
      }
    } on ApiException {
      // 서버 대화 검사 일시 실패로 통화가 끊기지 않게 합니다.
    }
  }

  void _onFamilyEvent(FamilyEvent e) {
    if (!mounted) return;
    // 내 기기가 올린 문장은 빼고 상대방 문장만 자막으로 보여 줍니다.
    if (e.type == 'call_caption' && !e.fromThisDevice && e.message.isNotEmpty && (e.callId == null || e.callId == _callId)) {
      _upsertCaption(id: e.utteranceId, text: e.message, partial: e.isPartial);
      return;
    }
    if (widget.localParticipantId == 'counterpart') return;
    if (e.type == 'call_warning' && (e.callId == null || _callId == null || e.callId == _callId)) {
      final exp = (e.explanation?.isNotEmpty ?? false)
          ? e.explanation!
          : (e.message.isNotEmpty ? e.message : '기관을 사칭하거나 적금 해지·안전계좌 이체를 요구하는 보이스피싱 의심 통화예요. 지금 바로 통화를 끊으세요.');
      setState(() {
        _eventWarningExplanation = exp;
        if (e.reasons.isNotEmpty) _eventWarningReasons = e.reasons;
      });
      _announceWarningOnce(exp, callId: e.callId ?? _callId);
    }
  }

  void _announceWarningOnce(String explanation, {String? callId}) {
    if (_warningAnnounced) return;
    _warningAnnounced = true;
    final shell = context.read<ShellCubit>();
    shell.announceCallWarningOnce(
      callId ?? _callId ?? '',
      '보이스피싱 위험 경고 · $explanation',
      toast: false,
      vibrate: callWarningVibration,
      speak: true,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _hangupFocus.requestFocus();
    });
  }

  void _syncCallRuntime(CallSession call) {
    if (!_rtcStarted && !call.isEnded) {
      if (widget.localParticipantId == call.callerId) {
        _rtcStarted = true;
        _rtc.startAsCaller(
          callId: call.id,
          localId: widget.localParticipantId,
          sendSignal: _family.sendRtcSignal,
          onStateChanged: _onRtcStateChanged,
        );
      } else if (call.isActive) {
        _rtcStarted = true;
        _rtc.startAsCallee(
          callId: call.id,
          localId: widget.localParticipantId,
          sendSignal: _family.sendRtcSignal,
          onStateChanged: _onRtcStateChanged,
        );
      }
    }

    if (call.isActive &&
        call.analyzed &&
        !_recordingStarted &&
        _recordingError == null) {
      _recordingStarted = true;
      final analyzer = _voiceAnalyzer;
      if (analyzer != null) {
        analyzer.setMuted(_muted);
        unawaited(
          analyzer.start(
            apiConfig: _family.apiConfig,
            onCaption: _onLocalCaption,
            onInspectConversation: (req) => _inspectTriggeredConversation(call.id, req),
            onStatusChanged: (status) {
              if (!mounted) return;
              setState(() => _voiceStatus = status);
            },
            onFailure: (msg) {
              if (!mounted) return;
              setState(() {
                _voiceStatus = null;
                _recordingError = msg;
              });
            },
          ),
        );
      } else if (_legacyRecorder != null) {
        _legacyRecorder!.setMuted(_muted);
        unawaited(
          _legacyRecorder!.start(
            onChunk: (_, _) async {},
            onFailure: (msg) {
              if (!mounted) return;
              setState(() => _recordingError = msg);
            },
          ),
        );
      }
    }

    if (call.isDanger && widget.localParticipantId != 'counterpart') {
      final exp = call.warningExplanation.isNotEmpty
          ? call.warningExplanation
          : '기관을 사칭하거나 적금 해지·안전계좌 이체를 요구하는 보이스피싱 의심 통화예요. 지금 바로 통화를 끊으세요.';
      _announceWarningOnce(exp, callId: call.id);
    }

    _syncElapsedTimer(call.status, call.answeredAt);

    if (call.isEnded) {
      _serverEnded = true;
      _stopCallMedia();
      _scheduleEndedAutoClose();
    }
  }

  Future<void> _answerCall(String callId) async {
    setState(() => _busy = true);
    final shell = context.read<ShellCubit>();
    try {
      if (!_rtcStarted) {
        _rtcStarted = true;
        // 음성 연결 준비가 늦거나 멈춰도 전화 받기는 막히지 않게 기다리지 않습니다.
        unawaited(
          _rtc.startAsCallee(
            callId: callId,
            localId: widget.localParticipantId,
            sendSignal: _family.sendRtcSignal,
            onStateChanged: _onRtcStateChanged,
          ),
        );
      }
      final updated = await _family.answerCall(callId);
      if (!mounted) return;
      setState(() => _busy = false);
      _syncCallRuntime(updated);
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      shell.say(e.message);
    }
  }

  Future<void> _endCall(String? callId) async {
    final targetId = callId ?? _callId;
    final warned =
        _eventWarningExplanation != null || (_family.state.snapshot?.callOrNull(targetId)?.isDanger ?? false);
    await _voiceAnalyzer?.stop();
    await _legacyRecorder?.stop();
    await _rtc.close();
    if (!mounted) return;
    if (targetId == null) {
      _localEnded = true;
      Navigator.of(context).maybePop();
      return;
    }
    setState(() => _busy = true);
    final shell = context.read<ShellCubit>();
    try {
      _serverEnded = true;
      await _family.endCall(targetId);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _localEnded = true;
        _showEndedResult = warned;
      });
      shell.say('통화를 종료했어요', toast: false);
      if (!warned) _scheduleEndedAutoClose();
    } on ApiException {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _localEnded = true;
      });
      _scheduleEndedAutoClose();
    }
  }

  void _toggleMute() {
    final next = !_muted;
    setState(() => _muted = next);
    _voiceAnalyzer?.setMuted(next);
    _legacyRecorder?.setMuted(next);
    unawaited(_rtc.setMicrophoneMuted(next));
  }

  void _toggleSpeaker() {
    final next = !_speakerphone;
    setState(() => _speakerphone = next);
    unawaited(_rtc.setSpeakerphoneEnabled(next));
  }

  static String _formatCallDuration(Duration d) {
    final total = d.isNegative ? 0 : d.inSeconds;
    final hours = total ~/ 3600;
    final mins = (total % 3600) ~/ 60;
    final secs = total % 60;
    String two(int n) => n.toString().padLeft(2, '0');
    if (hours > 0) return '$hours:${two(mins)}:${two(secs)}';
    return '${two(mins)}:${two(secs)}';
  }

  @override
  Widget build(BuildContext context) {
    return BlocConsumer<FamilyCubit, FamilyState>(
      listener: (context, state) {
        final call = state.snapshot?.callOrNull(_callId);
        if (call != null) {
          _syncCallRuntime(call);
        } else if (_callId != null && !_starting) {
          _serverEnded = true;
          _stopCallMedia();
          _scheduleEndedAutoClose();
        }
      },
      builder: (context, state) {
        final call = state.snapshot?.callOrNull(_callId);

        final status = _localEnded
            ? CallStatus.ended
            : (call?.status ?? (_starting ? CallStatus.ringing : CallStatus.ended));
        final effectiveCallerId = call?.callerId ?? widget.callerId;
        final effectiveCalleeId = call?.calleeId ?? widget.calleeId;
        final isIncoming =
            status == CallStatus.ringing &&
            effectiveCalleeId == widget.localParticipantId &&
            effectiveCallerId != widget.localParticipantId;

        final String peerName;
        final String peerPhone;
        if (widget.localParticipantId != effectiveCallerId && effectiveCallerId == 'guardian') {
          final g = state.snapshot?.guardian;
          peerName = g != null && g.name.isNotEmpty ? '보호자 ${g.name}' : '보호자';
          peerPhone = g != null && g.phone.isNotEmpty ? g.phone : '';
        } else if (widget.localParticipantId == 'guardian' &&
            (effectiveCallerId == 'senior' || effectiveCallerId == 'child')) {
          final m = state.snapshot?.memberOrNull(effectiveCallerId);
          peerName = m?.label ?? ((call?.peerName.isNotEmpty ?? false) ? call!.peerName : '가족');
          peerPhone = '';
        } else if (widget.localParticipantId == 'counterpart' &&
            (effectiveCalleeId == 'senior' || effectiveCalleeId == 'child')) {
          final m = state.snapshot?.memberOrNull(effectiveCalleeId);
          peerName = m?.label ?? '어르신';
          peerPhone = effectiveCalleeId == 'senior' ? '010-0000-0001' : '010-0000-0002';
        } else if (widget.localParticipantId == 'counterpart' &&
            (effectiveCallerId == 'senior' || effectiveCallerId == 'child')) {
          final m = state.snapshot?.memberOrNull(effectiveCallerId);
          peerName = m?.label ?? '어르신';
          peerPhone = effectiveCallerId == 'senior' ? '010-0000-0001' : '010-0000-0002';
        } else if (widget.localParticipantId == 'counterpart' &&
            (effectiveCalleeId == 'guardian' || effectiveCallerId == 'guardian')) {
          final g = state.snapshot?.guardian;
          peerName = g != null && g.name.isNotEmpty ? '보호자 ${g.name}' : '보호자';
          peerPhone = g != null && g.phone.isNotEmpty ? g.phone : '';
        } else {
          peerName = (call?.peerName.isNotEmpty ?? false)
              ? call!.peerName
              : (widget.peerName ?? (effectiveCalleeId == 'guardian' ? '보호자' : '시연 상대'));
          final rawPhone = (call?.peerPhone.isNotEmpty ?? false)
              ? call!.peerPhone
              : (widget.peerPhone ?? (effectiveCalleeId == 'guardian' ? '' : '02-0000-1332'));
          peerPhone = rawPhone == '앱 안 통화' ? '' : rawPhone;
        }

        final hasWarning = widget.localParticipantId != 'counterpart' &&
            ((call?.isDanger ?? false) || _eventWarningExplanation != null);
        final warningExplanation = (call?.warningExplanation.isNotEmpty ?? false)
            ? call!.warningExplanation
            : (_eventWarningExplanation ?? '기관을 사칭하거나 적금 해지·안전계좌 이체를 요구하는 보이스피싱 의심 통화예요. 지금 바로 통화를 끊으세요.');
        final warningReasons = (call?.warningReasons.isNotEmpty ?? false) ? call!.warningReasons : _eventWarningReasons;

        final String statusText;
        if (_starting) {
          statusText = '연결 중…';
        } else {
          switch (status) {
            case CallStatus.ringing:
              statusText = isIncoming ? '휴대전화' : '발신 중…';
            case CallStatus.active:
              final answeredAt = call?.answeredAt;
              statusText = answeredAt != null ? _formatCallDuration(_family.now().difference(answeredAt)) : '연결 중…';
            case CallStatus.ended:
              statusText = '통화 종료';
          }
        }

        final pad = MediaQuery.paddingOf(context);
        final displayName = peerName.isNotEmpty ? peerName : peerPhone;
        final analyzed = call?.analyzed ?? (effectiveCallerId == 'counterpart' || effectiveCalleeId == 'counterpart');

        if (status == CallStatus.ended && _showEndedResult) {
          return _CallEndedView(onConfirm: () => Navigator.of(context).maybePop());
        }

        final showWarning = hasWarning && !_warningDismissed && status != CallStatus.ended;
        final isProtectedLocal = analyzed && widget.localParticipantId != 'counterpart';
        final top = <Widget>[
          const SizedBox(height: 15),
          // Figma S2-02: 남보라 띠 "핑거벨이 통화를 확인하고 있어요" (외부 발신 기기는 "외부 통화", 가족 통화는 "앱 내 통화").
          Container(
            height: 72,
            padding: const EdgeInsets.only(left: 10, right: 20),
            decoration: BoxDecoration(color: _callAccent, borderRadius: BorderRadius.circular(36)),
            child: Row(
              children: [
                ExcludeSemantics(
                  child: Icon(
                    isProtectedLocal ? Icons.graphic_eq_rounded : Icons.call_rounded,
                    size: 20,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(width: 4),
                Flexible(
                  child: Text(
                    isProtectedLocal
                        ? '핑거벨이 통화를 확인하고 있어요'
                        : (analyzed ? '외부 통화' : '앱 내 통화'),
                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: Colors.white),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 34),
          Center(
            child: Container(
              width: 52,
              height: 52,
              decoration: const BoxDecoration(color: _callCard, shape: BoxShape.circle),
              child: const Icon(Icons.phone_outlined, size: 24, color: Colors.white),
            ),
          ),
          const SizedBox(height: 13),
          if (displayName.isNotEmpty)
            Text(
              displayName,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700, height: 1.27, color: Colors.white),
            ),
          const SizedBox(height: 10),
          Semantics(
            liveRegion: status != CallStatus.active,
            label: isIncoming && status == CallStatus.ringing && !_starting ? '전화가 걸려 왔어요, $statusText' : null,
            excludeSemantics: isIncoming && status == CallStatus.ringing && !_starting,
            child: Text(
              statusText,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 32,
                fontWeight: FontWeight.w700,
                height: 1.25,
                color: Colors.white,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
          ),
          // 시안에 없는 안내는 문제가 생겼을 때만 보여 줍니다.
          if (_rtcStatus == rtcFailedText && status != CallStatus.ended) ...[
            const SizedBox(height: 8),
            const Text(
              rtcFailedText,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500, color: Color(0xFFFF8A7E)),
            ),
          ],
          if (_voiceStatus != null && _recordingError == null && status != CallStatus.ended) ...[
            const SizedBox(height: 8),
            Text(
              _voiceStatus!,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500, color: _callSubText),
            ),
          ],
          if (_recordingError != null && status != CallStatus.ended) ...[
            const SizedBox(height: 8),
            Text(
              _recordingError!,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500, color: _callSubText),
            ),
          ],
          if (hasWarning && _warningDismissed && status != CallStatus.ended) ...[
            const SizedBox(height: 12),
            Semantics(
              button: true,
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () => setState(() => _warningDismissed = false),
                child: Container(
                  constraints: const BoxConstraints(minHeight: 48),
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                  decoration: BoxDecoration(color: _warnRed, borderRadius: BorderRadius.circular(12)),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.gpp_maybe_outlined, size: 20, color: Colors.white),
                      SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          '사기 전화일 수 있어요 · 경고 다시 보기',
                          style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: Colors.white),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
          if (analyzed && status != CallStatus.ended) ...[
            const SizedBox(height: 33),
            const Text(
              '실시간 자막',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, height: 1.3, color: _callSubText),
            ),
            const SizedBox(height: 10),
          ],
        ];

        // 시안처럼 가장 최근 두 문장만 큰 글씨로 보여 줍니다.
        final recent = _captions.length > 2 ? _captions.sublist(_captions.length - 2) : _captions;
        final captions = [
          for (final c in recent)
            Container(
              margin: const EdgeInsets.only(bottom: 10),
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
              decoration: BoxDecoration(color: _callCard, borderRadius: BorderRadius.circular(12)),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '상대방 · ${c.at}${c.partial ? ' · 실시간' : ''}',
                    style: const TextStyle(fontSize: 13, height: 1.3, color: _callSubText),
                  ),
                  const SizedBox(height: 11),
                  Text(
                    c.text,
                    style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w600,
                      height: 1.55,
                      color: c.partial ? Colors.white.withValues(alpha: 0.85) : Colors.white,
                    ),
                  ),
                ],
              ),
            ),
        ];

        Widget action(IconData icon, String label, VoidCallback? onPressed, {Color? bg, bool? toggled}) => Expanded(
          child: _CircleCallAction(
            icon: icon,
            label: label,
            backgroundColor: bg ?? (toggled == true ? Colors.white : _callCard),
            foregroundColor: toggled == true ? Colors.black : Colors.white,
            toggled: toggled,
            busy: bg != null && _busy,
            onPressed: onPressed,
          ),
        );

        final Widget bottom;
        if (showWarning) {
          // Figma S2-03 아래쪽: [통화 끊기] 흰 버튼과 "계속 통화".
          bottom = Padding(
            padding: EdgeInsets.fromLTRB(16, 0, 16, math.max(60, pad.bottom + 8)),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Focus(
                  focusNode: _hangupFocus,
                  child: _FlatButton(
                    '통화 끊기',
                    background: Colors.white,
                    foreground: _ink,
                    busy: _busy,
                    onPressed: _busy ? null : () => _endCall(call?.id),
                  ),
                ),
                const SizedBox(height: 20),
                Semantics(
                  button: true,
                  child: InkWell(
                    onTap: _busy ? null : () => setState(() => _warningDismissed = true),
                    child: const Padding(
                      padding: EdgeInsets.symmetric(vertical: 12),
                      child: Text(
                        '계속 통화',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, height: 1.15, color: Colors.white),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          );
        } else {
          bottom = Padding(
            padding: EdgeInsets.fromLTRB(11, 0, 11, math.max(47, pad.bottom + 8)),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (status == CallStatus.ringing && isIncoming && call != null) ...[
                  action(Icons.call_end_rounded, '거절', _busy ? null : () => _endCall(call.id), bg: _callRed),
                  action(Icons.call_rounded, '받기', _busy ? null : () => _answerCall(call.id), bg: _callGreen),
                ] else if (status != CallStatus.ended) ...[
                  action(_muted ? Icons.mic_off_outlined : Icons.mic_none_rounded, '음소거', _toggleMute, toggled: _muted),
                  action(Icons.volume_up_outlined, '스피커', _toggleSpeaker, toggled: _speakerphone),
                  action(Icons.call_outlined, '종료', _busy ? null : () => _endCall(call?.id), bg: _callRed),
                ],
              ],
            ),
          );
        }

        final topBlock = Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: top),
        );
        final captionBlock = Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: captions),
        );
        // Figma S2-03: 통화 화면 위쪽 480을 빨간 경고가 덮고, 그 아래로 마지막 자막이 비칩니다.
        final warningPanel = showWarning
            ? _CallWarningPanel(explanation: warningExplanation, reasons: warningReasons, topPadding: pad.top)
            : null;

        return Theme(
          data: Theme.of(context).copyWith(
            splashFactory: NoSplash.splashFactory,
            splashColor: Colors.transparent,
            highlightColor: Colors.transparent,
          ),
          child: ColoredBox(
            color: CallUiColors.of(highContrast: context.fb.cardBorder != null).callBg,
            child: LayoutBuilder(
              builder: (context, constraints) {
                final body = constraints.hasBoundedHeight
                    ? Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          SizedBox(height: pad.top),
                          ExcludeSemantics(excluding: showWarning, child: topBlock),
                          Expanded(child: SingleChildScrollView(child: captionBlock)),
                          bottom,
                        ],
                      )
                    : Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          // 시트처럼 높이가 열려 있어도 빨간 경고가 아래 버튼을 덮지 않게 합니다.
                          ConstrainedBox(
                            constraints: BoxConstraints(minHeight: showWarning ? pad.top + 480 + 24 : 0),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                SizedBox(height: pad.top),
                                ExcludeSemantics(excluding: showWarning, child: topBlock),
                                captionBlock,
                              ],
                            ),
                          ),
                          const SizedBox(height: 24),
                          bottom,
                        ],
                      );
                if (warningPanel == null) return body;
                return Stack(
                  children: [
                    body,
                    Positioned(top: 0, left: 0, right: 0, child: warningPanel),
                  ],
                );
              },
            ),
          ),
        );
      },
    );
  }
}

// Figma S2 통화 화면 색 (바탕은 CallUiColors.callBg).
const _callCard = Color(0xFF2D2F3B);
const _callAccent = Color(0xFF5046E5);
const _callSubText = Color(0xFFCFD1DD);
const _callRed = Color(0xFFFC5D4A);
const _callGreen = Color(0xFF248A3D);
const _warnRed = Color(0xFFFF5B4C);
const _ink = Color(0xFF1B1D2A);
const _teal = Color(0xFF27ADA4);

/// 통화 화면의 동그란 아이콘 버튼(60)과 아래 글자 라벨.
class _CircleCallAction extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color backgroundColor;
  final Color foregroundColor;
  final bool? toggled;
  final bool busy;
  final VoidCallback? onPressed;

  const _CircleCallAction({
    required this.icon,
    required this.label,
    required this.backgroundColor,
    required this.foregroundColor,
    this.toggled,
    this.busy = false,
    this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final enabled = onPressed != null && !busy;
    return Semantics(
      button: true,
      enabled: enabled,
      toggled: toggled,
      label: busy ? '$label, 처리 중' : label,
      onTap: enabled ? onPressed : null,
      excludeSemantics: true,
      child: InkWell(
        borderRadius: BorderRadius.circular(24),
        onTap: enabled ? onPressed : null,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Opacity(
              opacity: enabled || busy ? 1 : 0.45,
              child: Container(
                width: 60,
                height: 60,
                alignment: Alignment.center,
                decoration: BoxDecoration(color: backgroundColor, shape: BoxShape.circle),
                child: busy
                    ? SizedBox(
                        width: 24,
                        height: 24,
                        child: CircularProgressIndicator(strokeWidth: 2.5, color: foregroundColor),
                      )
                    : Icon(icon, size: 24, color: foregroundColor),
              ),
            ),
            const SizedBox(height: 14),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                label,
                maxLines: 1,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w500, height: 1.25, color: _callSubText),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 시안의 높이 53 둥근 사각 버튼 ([통화 끊기] · [확인]).
class _FlatButton extends StatelessWidget {
  final String label;
  final Color background;
  final Color foreground;
  final bool busy;
  final VoidCallback? onPressed;

  const _FlatButton(this.label, {required this.background, required this.foreground, this.busy = false, this.onPressed});

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    enabled: onPressed != null,
    child: Material(
      color: background,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onPressed,
        child: SizedBox(
          height: 53,
          child: Center(
            child: busy
                ? SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2.5, color: foreground))
                : Text(label, style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: foreground)),
          ),
        ),
      ),
    ),
  );
}

/// Figma S2-03 위쪽 빨간 경고 (기획서 5.3, 7.3: 깜박이지 않음, 쉬운 설명).
class _CallWarningPanel extends StatelessWidget {
  final String explanation;
  final List<String> reasons;
  final double topPadding;

  const _CallWarningPanel({required this.explanation, required this.reasons, required this.topPadding});

  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: true,
    container: true,
    label: ['보이스피싱 위험 경고. $explanation', ...reasons].join(' '),
    excludeSemantics: true,
    child: Container(
      height: topPadding + 480,
      color: context.fb.cardBorder != null ? context.fb.redStrong : _warnRed,
      padding: EdgeInsets.fromLTRB(16, topPadding + 88, 16, 0),
      child: Column(
        children: [
          const Icon(Icons.gpp_maybe_outlined, size: 110, color: _ink),
          const SizedBox(height: 11),
          const Text(
            '사기 전화일 수\n있어요!',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 32, fontWeight: FontWeight.w800, height: 1.3, color: _ink),
          ),
          const SizedBox(height: 17),
          Text(
            explanation,
            textAlign: TextAlign.center,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700, height: 1.3, color: _ink),
          ),
          const SizedBox(height: 21),
          Container(
            height: 32,
            decoration: BoxDecoration(color: const Color(0xFFFAF0EF), borderRadius: BorderRadius.circular(16)),
            child: const Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.graphic_eq_rounded, size: 16, color: Color(0xFF543F46)),
                SizedBox(width: 6),
                Text(
                  '진동·경고음 울리는 중',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: Color(0xFF543F46)),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}

/// Figma S2-04 "통화를 끝냈어요": 경고가 뜬 통화를 끊은 뒤 보여 줍니다.
class _CallEndedView extends StatelessWidget {
  final VoidCallback onConfirm;
  const _CallEndedView({required this.onConfirm});

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    Widget done(String text) => Row(
      children: [
        const SizedBox(width: 13),
        const Icon(Icons.check, size: 27, color: _ink),
        const SizedBox(width: 4),
        Expanded(
          child: Text(
            text,
            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w500, height: 1.25, color: Color(0xFF2E2D32)),
          ),
        ),
      ],
    );
    final head = [
      SizedBox(height: pad.top + 81),
      Center(
        child: Container(
          width: 110,
          height: 110,
          decoration: const BoxDecoration(color: _teal, shape: BoxShape.circle),
          child: const Icon(Icons.check, size: 80, color: _ink),
        ),
      ),
      const SizedBox(height: 28),
      Semantics(
        liveRegion: true,
        header: true,
        child: const Text(
          '통화를 끝냈어요',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700, height: 1.27, color: _ink),
        ),
      ),
      const SizedBox(height: 27),
      done('보호자에게 바로 알렸어요'),
      const SizedBox(height: 22),
      done('주의 모드가 24시간 켜졌어요'),
    ];
    final button = Padding(
      padding: EdgeInsets.only(bottom: math.max(29, pad.bottom + 8)),
      child: _FlatButton('확인', background: _callAccent, foreground: Colors.white, onPressed: onConfirm),
    );
    return ColoredBox(
      color: Colors.white,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: LayoutBuilder(
          builder: (context, constraints) => constraints.hasBoundedHeight
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(child: SingleChildScrollView(child: Column(children: head))),
                    button,
                  ],
                )
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [...head, const SizedBox(height: 40), button],
                ),
        ),
      ),
    );
  }
}
