import 'dart:async';

import 'package:core_api/core_api.dart';
import 'package:core_family/core_family.dart';
import 'package:core_shell/core_shell.dart';
import 'package:core_ui/core_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import 'call_colors.dart';
import 'chunk_recorder.dart';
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
  final CallChunkRecorder? chunkRecorder;
  final Duration endedAutoCloseDelay;
  final Future<void> Function({
    required String callerId,
    required String calleeId,
    String? peerName,
    String? peerPhone,
  })?
  onSwitchCall;

  const CallSheet({
    super.key,
    required this.localParticipantId,
    required this.callerId,
    required this.calleeId,
    this.peerPhone,
    this.peerName,
    this.initialCallId,
    this.rtcSession,
    this.chunkRecorder,
    this.endedAutoCloseDelay = const Duration(milliseconds: 900),
    this.onSwitchCall,
  });

  @override
  State<CallSheet> createState() => _CallSheetState();
}

class _CallSheetState extends State<CallSheet> {
  late final FamilyCubit _family;
  late final RtcPeerSession _rtc;
  late final CallChunkRecorder _recorder;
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
  String? _recordingError;
  bool _warningAnnounced = false;
  bool _warningDismissed = false;
  bool _showEndedResult = false;
  String? _eventWarningExplanation;
  List<String> _eventWarningReasons = const [];

  @override
  void initState() {
    super.initState();
    _family = context.read<FamilyCubit>();
    _rtc = widget.rtcSession ?? FlutterWebRtcPeerSession();
    _recorder = widget.chunkRecorder ?? RecordChunkRecorder();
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
    _recorder.stop();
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
    _recorder.stop();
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

  void _onFamilyEvent(FamilyEvent e) {
    if (!mounted) return;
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

    if (call.isActive && call.analyzed && !_recordingStarted && _recordingError == null) {
      _recordingStarted = true;
      _recorder.start(
        onChunk: (b64, fmt) async {
          if (!mounted) return;
          try {
            await _family.sendCallAudio(call.id, audioBase64: b64, audioFormat: fmt);
          } on ApiException {
            // 조각 업로드 실패로 통화가 끊기지 않게 합니다.
          }
        },
        onFailure: (msg) {
          if (!mounted) return;
          setState(() => _recordingError = msg);
        },
      );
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
    await _recorder.stop();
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
    unawaited(_rtc.setMicrophoneMuted(next));
  }

  void _toggleSpeaker() {
    final next = !_speakerphone;
    setState(() => _speakerphone = next);
    unawaited(_rtc.setSpeakerphoneEnabled(next));
  }

  Future<void> _switchToGuardianCall({
    required String? callId,
    required String memberId,
    required Guardian? guardian,
  }) async {
    final nav = Navigator.of(context);
    final targetId = callId ?? _callId;
    _endedTimer?.cancel();
    _elapsedTimer?.cancel();
    if (mounted) setState(() => _busy = true);
    await _recorder.stop();
    await _rtc.close();
    if (targetId != null && !_serverEnded && !_family.isClosed) {
      _serverEnded = true;
      try {
        await _family.endCall(targetId);
      } on ApiException {
        // 기존 통화 종료 요청이 실패해도 보호자 통화로 전환합니다.
      }
    }
    await nav.maybePop();
    final switchCall = widget.onSwitchCall;
    if (switchCall != null) {
      await switchCall(
        callerId: memberId == 'guardian' ? 'senior' : memberId,
        calleeId: 'guardian',
        peerName: guardian != null && guardian.name.isNotEmpty ? '보호자 ${guardian.name}' : '보호자',
        peerPhone: guardian?.phone,
      );
      return;
    }
    final navContext = nav.context;
    if (!navContext.mounted) return;
    await openCallSheet(
      navContext,
      callerId: memberId == 'guardian' ? 'senior' : memberId,
      calleeId: 'guardian',
      peerName: guardian != null && guardian.name.isNotEmpty ? '보호자 ${guardian.name}' : '보호자',
      peerPhone: guardian?.phone,
    );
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

        final mediaPadding = MediaQuery.paddingOf(context);
        final displayName = peerName.isNotEmpty ? peerName : peerPhone;
        final subPhone = (peerName.isNotEmpty && peerPhone.isNotEmpty && peerPhone != peerName) ? peerPhone : '';
        final analyzed = call?.analyzed ?? (effectiveCallerId == 'counterpart' || effectiveCalleeId == 'counterpart');

        if (status == CallStatus.ended && _showEndedResult) {
          return _CallEndedView(onConfirm: () => Navigator.of(context).maybePop());
        }

        void callGuardian() {
          final member = effectiveCallerId == 'counterpart' ? effectiveCalleeId : effectiveCallerId;
          _switchToGuardianCall(callId: call?.id, memberId: member, guardian: state.snapshot?.guardian);
        }

        if (hasWarning && !_warningDismissed && status != CallStatus.ended) {
          return _CallWarningView(
            explanation: warningExplanation,
            reasons: warningReasons,
            hangupFocus: _hangupFocus,
            busy: _busy,
            topPadding: mediaPadding.top,
            onHangup: () => _endCall(call?.id),
            onContinue: () => setState(() => _warningDismissed = true),
            onCallGuardian: callGuardian,
          );
        }

        const white70 = Color(0xB3FFFFFF);
        final topSection = Column(
          children: [
            // Figma 2단계: 남보라 띠 "핑거벨이 통화를 확인하고 있어요" (가족 통화는 분석하지 않아 "앱 내 통화").
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
              decoration: BoxDecoration(color: _callAccent, borderRadius: BorderRadius.circular(99)),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ExcludeSemantics(
                    child: Icon(
                      analyzed ? Icons.graphic_eq_rounded : Icons.call_rounded,
                      size: 16,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      analyzed ? '핑거벨이 통화를 확인하고 있어요' : '앱 내 통화',
                      style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: Colors.white),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 18),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: .12),
                borderRadius: BorderRadius.circular(99),
              ),
              child: const Text(
                '시연용 화면',
                style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: white70),
              ),
            ),
            const SizedBox(height: 12),
            if (displayName.isNotEmpty)
              Text(
                displayName,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w800, height: 1.35, color: Colors.white),
              ),
            if (subPhone.isNotEmpty)
              Text(
                subPhone,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 15, color: white70),
              ),
            const SizedBox(height: 6),
            Semantics(
              liveRegion: status != CallStatus.active,
              label: isIncoming && status == CallStatus.ringing && !_starting ? '전화가 걸려 왔어요, $statusText' : null,
              excludeSemantics: isIncoming && status == CallStatus.ringing && !_starting,
              child: Text(
                statusText,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 38,
                  fontWeight: FontWeight.w800,
                  height: 1.3,
                  color: Colors.white,
                  fontFeatures: [FontFeature.tabularFigures()],
                ),
              ),
            ),
            const SizedBox(height: 4),
            const Text(
              '앱 내 인터넷 음성 통화',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13.5, color: white70),
            ),
            if (_rtcStatus != null && status != CallStatus.ended) ...[
              const SizedBox(height: 10),
              Text(
                _rtcStatus!,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w500,
                  color: _rtcStatus == rtcFailedText ? const Color(0xFFFF8A7E) : white70,
                ),
              ),
            ],
            if (_recordingError != null && status != CallStatus.ended) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                decoration: BoxDecoration(color: _callCard, borderRadius: BorderRadius.circular(12)),
                child: Text(
                  _recordingError!,
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500, color: white70),
                ),
              ),
            ],
            if (hasWarning && _warningDismissed && status != CallStatus.ended) ...[
              const SizedBox(height: 16),
              Semantics(
                button: true,
                child: InkWell(
                  borderRadius: BorderRadius.circular(14),
                  onTap: () => setState(() => _warningDismissed = false),
                  child: Container(
                    constraints: const BoxConstraints(minHeight: 57),
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                    decoration: BoxDecoration(color: context.fb.red, borderRadius: BorderRadius.circular(14)),
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.gpp_maybe_outlined, size: 20, color: Colors.white),
                        SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            '사기 전화일 수 있어요 · 경고 다시 보기',
                            style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w800, color: Colors.white),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ],
        );

        Widget action(IconData icon, String label, VoidCallback? onPressed, {Color? bg, bool? toggled}) => Expanded(
          child: _CircleCallAction(
            icon: icon,
            label: label,
            backgroundColor: bg ?? (toggled == true ? Colors.white : _callCard),
            foregroundColor: toggled == true ? Colors.black : Colors.white,
            labelColor: white70,
            toggled: toggled,
            busy: bg != null && _busy,
            onPressed: onPressed,
          ),
        );

        final bottomSection = Column(
          children: [
            if (status == CallStatus.ringing && isIncoming && call != null)
              Row(
                children: [
                  action(Icons.call_end_rounded, '거절', _busy ? null : () => _endCall(call.id), bg: _callRed),
                  action(Icons.call_rounded, '받기', _busy ? null : () => _answerCall(call.id), bg: _callGreen),
                ],
              )
            else if (status != CallStatus.ended)
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  action(Icons.mic_off_rounded, '음소거', _toggleMute, toggled: _muted),
                  action(Icons.volume_up_rounded, '스피커', _toggleSpeaker, toggled: _speakerphone),
                  action(Icons.call_end_rounded, '통화 종료', _busy ? null : () => _endCall(call?.id), bg: _callRed),
                ],
              ),
            const SizedBox(height: 20),
            const Text(
              '시연용 음성 통화 · 실제 전화 연결 없음',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12.5, color: Color(0x99FFFFFF)),
            ),
          ],
        );

        final padding = EdgeInsets.fromLTRB(20, mediaPadding.top + 20, 20, mediaPadding.bottom + 20);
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
                if (!constraints.hasBoundedHeight) {
                  return Padding(
                    padding: padding,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [topSection, const SizedBox(height: 40), bottomSection],
                    ),
                  );
                }
                return SingleChildScrollView(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(minHeight: constraints.maxHeight),
                    child: Padding(
                      padding: padding,
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [topSection, const SizedBox(height: 40), bottomSection],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        );
      },
    );
  }
}

// Figma 2단계 통화 화면 색: 남보라 띠, 조금 밝은 카드, 빨강 종료, 초록 받기 (바탕은 CallUiColors.callBg).
const _callCard = Color(0xFF3A3E55);
const _callAccent = Color(0xFF5145E7);
const _callRed = Color(0xFFE5483A);
const _callGreen = Color(0xFF248A3D);

/// 통화 화면의 동그란 아이콘 버튼과 아래 글자 라벨.
class _CircleCallAction extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color backgroundColor;
  final Color foregroundColor;
  final Color labelColor;
  final bool? toggled;
  final bool busy;
  final VoidCallback? onPressed;

  const _CircleCallAction({
    required this.icon,
    required this.label,
    required this.backgroundColor,
    required this.foregroundColor,
    required this.labelColor,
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
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 64, minHeight: 64),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Opacity(
                opacity: enabled || busy ? 1 : 0.45,
                child: Container(
                  width: 64,
                  height: 64,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(color: backgroundColor, shape: BoxShape.circle),
                  child: busy
                      ? SizedBox(
                          width: 24,
                          height: 24,
                          child: CircularProgressIndicator(strokeWidth: 2.5, color: foregroundColor),
                        )
                      : Icon(icon, size: 28, color: foregroundColor),
                ),
              ),
              const SizedBox(height: 8),
              FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  label,
                  maxLines: 1,
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, height: 1.25, color: labelColor),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Figma 2단계 큰 경고 (기획서 5.3, 7.3: 깜박이지 않음, 쉬운 설명, [통화 끊기]):
/// 위쪽 빨간 머리("사기 전화일 수 있어요!") + 아래 짙은 본문([통화 끊기], 계속 통화, [사기 신고·도움]).
class _CallWarningView extends StatelessWidget {
  final String explanation;
  final List<String> reasons;
  final FocusNode hangupFocus;
  final bool busy;
  final double topPadding;
  final VoidCallback onHangup;
  final VoidCallback onContinue;
  final VoidCallback? onCallGuardian;

  const _CallWarningView({
    required this.explanation,
    required this.reasons,
    required this.hangupFocus,
    required this.busy,
    required this.topPadding,
    required this.onHangup,
    required this.onContinue,
    this.onCallGuardian,
  });

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    const white = Colors.white;
    return _FillOrScroll(
      color: CallUiColors.of(highContrast: context.fb.cardBorder != null).callBg,
      child: Semantics(
        liveRegion: true,
        container: true,
        label: '보이스피싱 위험 경고. $explanation',
        child: FocusTraversalGroup(
          policy: OrderedTraversalPolicy(),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                color: c.cardBorder != null ? c.redStrong : c.red,
                padding: EdgeInsets.fromLTRB(24, topPadding + 28, 24, 28),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Semantics(
                          label: '위험 경고',
                          child: const Icon(Icons.gpp_maybe_outlined, size: 40, color: white),
                        ),
                        const SizedBox(width: 10),
                        const Flexible(
                          child: Text(
                            '보이스피싱 위험 경고',
                            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: white),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    const Text(
                      '사기 전화일 수 있어요!',
                      style: TextStyle(
                        fontSize: 32,
                        fontWeight: FontWeight.w800,
                        height: 1.3,
                        letterSpacing: -.8,
                        color: white,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      explanation,
                      style: const TextStyle(fontSize: 17, height: 1.5, fontWeight: FontWeight.w700, color: white),
                    ),
                    for (final r in reasons)
                      BulletText(
                        r,
                        style: const TextStyle(fontSize: 14, height: 1.5, color: white, fontWeight: FontWeight.w600),
                      ),
                    const SizedBox(height: 16),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                      decoration: BoxDecoration(
                        color: white.withValues(alpha: .22),
                        borderRadius: BorderRadius.circular(99),
                      ),
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.vibration_rounded, size: 16, color: white),
                          SizedBox(width: 6),
                          Flexible(
                            child: Text(
                              '진동·경고음으로 알렸어요',
                              style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: white),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 28, 20, 28),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Focus(
                      focusNode: hangupFocus,
                      child: FbButton(
                        '통화 끊기',
                        variant: FbButtonVariant.white,
                        busy: busy,
                        onPressed: busy ? null : onHangup,
                      ),
                    ),
                    const SizedBox(height: 4),
                    FbTextButton('계속 통화', color: white, fontSize: 15.5, onPressed: busy ? null : onContinue),
                    const SizedBox(height: 8),
                    FraudHelpButton(onCallGuardian: onCallGuardian),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Figma 2단계 "통화를 끝냈어요": 경고가 뜬 통화를 끊은 뒤 보여 줍니다.
class _CallEndedView extends StatelessWidget {
  final VoidCallback onConfirm;
  const _CallEndedView({required this.onConfirm});

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    final pad = MediaQuery.paddingOf(context);
    Widget done(String text) => Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        children: [
          Icon(FbIcons.check, size: 20, color: c.tealStrong),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: c.ink),
            ),
          ),
        ],
      ),
    );
    return _FillOrScroll(
      color: c.card,
      padding: EdgeInsets.fromLTRB(24, pad.top + 16, 24, pad.bottom + 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Align(alignment: Alignment.centerLeft, child: Brand()),
          const SizedBox(height: 64),
          Center(
            child: Container(
              width: 104,
              height: 104,
              decoration: BoxDecoration(color: c.tealSoft, shape: BoxShape.circle),
              child: Icon(FbIcons.check, size: 52, color: c.teal),
            ),
          ),
          const SizedBox(height: 24),
          Semantics(
            liveRegion: true,
            header: true,
            child: Text(
              '통화를 끝냈어요',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 26, fontWeight: FontWeight.w800, letterSpacing: -.6, color: c.ink),
            ),
          ),
          const SizedBox(height: 28),
          done('보호자에게 바로 알렸어요'),
          done('주의 모드가 24시간 켜졌어요'),
          const SizedBox(height: 40),
          FbButton('확인', onPressed: onConfirm),
        ],
      ),
    );
  }
}

/// 높이가 정해져 있으면 화면을 [color]로 채우고 스크롤하며, 시트처럼 높이가 열려 있으면 내용 높이만 차지합니다.
class _FillOrScroll extends StatelessWidget {
  final Color color;
  final EdgeInsets padding;
  final Widget child;

  const _FillOrScroll({required this.color, required this.child, this.padding = EdgeInsets.zero});

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => ColoredBox(
      color: color,
      child: constraints.hasBoundedHeight
          ? SizedBox(
              height: constraints.maxHeight,
              child: SingleChildScrollView(padding: padding, child: child),
            )
          : Padding(padding: padding, child: child),
    ),
  );
}
