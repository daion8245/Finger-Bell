import 'dart:async';
import 'dart:math' as math;

import 'package:core_family/core_family.dart';
import 'package:core_shell/core_shell.dart';
import 'package:feature_call/feature_call.dart';
import 'package:feature_sos/feature_sos.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../app_links.dart';
import 'feedback_service.dart';
import 'layouts.dart';
import 'shake_watcher.dart';
import 'startup_views.dart';
import 'toast.dart';

/// 앱 셸: 서버 연결 → 모바일 레이아웃 → 그 위의 SOS 화면·토스트.
/// 실시간 이벤트에 반응하고(다른 기기 알림), 피드백 요청을 진동·음성으로 내보냅니다.
/// 고른 사용자로 가족 인터넷 전화(Asterisk)에 등록하고, 걸려 온 전화·문자를 띄웁니다.
class AppShell extends StatefulWidget {
  static final navigatorKey = GlobalKey<NavigatorState>();

  final String serverAddress;

  const AppShell({super.key, required this.serverAddress});

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  final _toast = GlobalKey<ToastHostState>();
  late final _shake = AnimationController(vsync: this, duration: const Duration(milliseconds: 900));
  final List<StreamSubscription<dynamic>> _subs = [];
  AppLifecycleState? _lifecycleState;
  String? _shownIncomingCallKey;

  bool get _isForeground =>
      (_lifecycleState ?? AppLifecycleState.resumed) == AppLifecycleState.resumed;

  @override
  void initState() {
    super.initState();
    _lifecycleState = WidgetsBinding.instance.lifecycleState;
    WidgetsBinding.instance.addObserver(this);
    final shell = context.read<ShellCubit>();
    _subs
      ..add(shell.feedback.listen(_onFeedback))
      ..add(context.read<FamilyCubit>().events.listen(_onEvent));
    context.read<SipPhone?>()?.register(shell.state.persona.name);
    WidgetsBinding.instance.addPostFrameCallback((_) => _maybeShowIncomingCall());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _lifecycleState = state;
    if (state == AppLifecycleState.resumed) {
      final family = context.read<FamilyCubit>();
      if (!family.isClosed) {
        family.reconnectRealtime();
      }
      if (family.state.status != FamilyStatus.loading && !family.isClosed) {
        unawaited(
          family.refresh().then((_) {
            if (mounted) _maybeShowIncomingCall();
          }),
        );
      } else {
        _maybeShowIncomingCall();
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    for (final s in _subs) {
      s.cancel();
    }
    _shake.dispose();
    super.dispose();
  }

  void _onFeedback(FeedbackRequest f) {
    if (!mounted || !_isForeground) return;
    final prefs = context.read<ShellCubit>().state.prefs;
    final out = context.read<FeedbackOutput>();
    if (f.toast) _toast.currentState?.show(f.message);
    if (prefs.sound && f.alertSound) out.playAlertTone();
    if (f.vibrate.isNotEmpty && prefs.haptics) {
      out.vibrate(f.vibrate, playSound: false, playHaptics: true);
    }
    if (prefs.voice && f.speak) out.speak(f.message);
  }

  void _maybeShowIncomingCall() {
    if (!mounted || !_isForeground) return;
    final familyCubit = context.read<FamilyCubit>();
    final activeCall = familyCubit.state.snapshot?.activeCall;
    if (activeCall == null || !activeCall.isRinging || familyCubit.isCallEnding(activeCall.id)) {
      _shownIncomingCallKey = null;
      return;
    }
    final shellState = context.read<ShellCubit>().state;
    final myId = shellState.callParticipantId;
    if (activeCall.calleeId != myId) return;
    final key = '${activeCall.id}:$myId';
    if (_shownIncomingCallKey == key) return;
    _shownIncomingCallKey = key;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_isForeground) return;
      final currentCall = familyCubit.state.snapshot?.activeCall;
      final shell = context.read<ShellCubit>();
      final currentId = shell.state.callParticipantId;
      if (currentCall == null ||
          currentCall.id != activeCall.id ||
          !currentCall.isRinging ||
          familyCubit.isCallEnding(currentCall.id) ||
          currentCall.calleeId != currentId) {
        return;
      }
      unawaited(AppLinks.openIncomingCall(shell, callId: currentCall.id));
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// 서버 이벤트에 반응합니다. 이 기기에서 한 일은 이미 안내했으므로 건너뜁니다.
  void _onEvent(FamilyEvent e) {
    if (!mounted) return;
    final shell = context.read<ShellCubit>();
    if (shell.state.prefs.externalPhone && e.type != 'reset') return;
    final persona = shell.state.persona;
    switch (e.type) {
      case 'reset':
        if (!e.fromThisDevice) {
          shell.reset();
          if (_isForeground) shell.say(e.message);
        }
      case 'call_warning':
        if (!_isForeground || e.fromThisDevice || e.message.isEmpty) return;
        final family = context.read<FamilyCubit>().state;
        final mine = family.isReady ? family.data.accountOf(persona)?.id : persona.memberId;
        if (persona == Persona.guardian) {
          shell.announceCallWarningOnce(
            'guardian:${e.callId ?? ''}',
            e.message,
            toast: true,
            vibrate: callWarningVibration,
          );
        } else if (mine != null && mine == e.memberId) {
          final exp = (e.explanation?.isNotEmpty ?? false) ? e.explanation! : e.message;
          shell.announceCallWarningOnce(
            e.callId ?? '',
            '보이스피싱 위험 경고 · $exp',
            toast: false,
            vibrate: callWarningVibration,
          );
        }
      default:
        if (!_isForeground || e.fromThisDevice || e.message.isEmpty) return;
        const forGuardian = {
          'request',
          'reconfirm',
          'caution_mode',
          'cancelled',
          'freeze',
          'blocked',
          'expired',
          'transfer',
          'savings_cancel',
          'loan_apply',
          'loan_limit_warning',
          'payment',
          'mode',
          'pairing',
        };
        const forMember = {
          'sms',
          'decision',
          'extend',
          'reconfirm',
          'caution_mode',
          'freeze',
          'unfreeze',
          'mode',
          'limit',
          'deposit',
          'savings_cancel',
          'loan_apply',
        };
        final family = context.read<FamilyCubit>().state;
        final mine = family.isReady ? family.data.accountOf(persona)?.id : persona.memberId;
        if (persona == Persona.guardian && (forGuardian.contains(e.type) || (e.type == 'sms' && e.level == 'danger'))) {
          final vib = e.type == 'freeze' ? sosVibration : const [60];
          final danger = e.type == 'freeze' || (e.type == 'sms' && e.level == 'danger');
          shell.say(e.message, vibrate: vib, alertSound: danger);
        } else if (mine != null && mine == e.memberId && forMember.contains(e.type)) {
          // 일반 문자 도착 알림은 문자 앱의 몫입니다. 핑거벨은 위험·주의 문자만 알립니다.
          if (e.type == 'sms' && e.level != 'danger' && e.level != 'caution') return;
          final dangerSms = e.type == 'sms' && e.level == 'danger';
          final vib = dangerSms ? const [80, 40, 80] : const [60];
          shell.say(e.message, vibrate: vib, alertSound: dangerSms || e.type == 'freeze');
        }
    }
  }

  void _closeSheets() {
    AppShell.navigatorKey.currentState?.popUntil((route) => route.isFirst);
  }

  /// 가족 내선의 이름 (모르는 내선·서버 문자는 null).
  String? _nameOf(String? ext) {
    final data = context.read<FamilyCubit>().state.snapshot;
    return data == null || ext == null ? null : familyContacts(data)[ext];
  }

  void _onIncomingCall(PhoneState s) {
    final name = _nameOf(s.peer) ?? s.peer ?? '';
    final nav = AppShell.navigatorKey.currentContext;
    if (nav != null) openSipCallSheet(nav, name: name);
    context.read<ShellCubit>().say('$name님에게서 전화가 왔어요', toast: false, vibrate: const [300, 150, 300, 150, 300]);
  }

  void _onText(ChatMessage m) {
    final name = _nameOf(m.peer);
    context.read<ShellCubit>().say(name == null ? m.text : '$name님 문자: ${m.text}', vibrate: const [60, 80, 60]);
  }

  @override
  Widget build(BuildContext context) {
    return MultiBlocListener(
      listeners: [
        BlocListener<ShellCubit, ShellState>(
          listenWhen: (a, b) => a.closeSheetsTick != b.closeSheetsTick,
          listener: (_, _) {
            _closeSheets();
            _maybeShowIncomingCall();
          },
        ),
        BlocListener<ShellCubit, ShellState>(
          listenWhen: (a, b) =>
              (a.persona != b.persona || a.prefs.externalPhone != b.prefs.externalPhone) &&
              a.closeSheetsTick == b.closeSheetsTick,
          listener: (_, _) => _maybeShowIncomingCall(),
        ),
        BlocListener<ShellCubit, ShellState>(
          listenWhen: (a, b) => a.shakeTick != b.shakeTick,
          listener: (_, _) => _shake.forward(from: 0),
        ),
        BlocListener<FamilyCubit, FamilyState>(
          listenWhen: (a, b) =>
              a.snapshot?.activeCall?.id != b.snapshot?.activeCall?.id ||
              a.snapshot?.activeCall?.status != b.snapshot?.activeCall?.status,
          listener: (_, _) => _maybeShowIncomingCall(),
        ),
        BlocListener<ShellCubit, ShellState>(
          listenWhen: (a, b) => a.persona != b.persona,
          listener: (context, s) => context.read<SipPhone?>()?.register(s.persona.name),
        ),
        if (context.read<SipPhone?>() != null) ...[
          BlocListener<SipPhone, PhoneState>(
            listenWhen: (a, b) => a.call == null && b.call != null && b.incoming,
            listener: (_, s) => _onIncomingCall(s),
          ),
          BlocListener<SipPhone, PhoneState>(
            listenWhen: (a, b) => b.messages.length > a.messages.length && !b.messages.last.mine,
            listener: (_, s) => _onText(s.messages.last),
          ),
        ],
      ],
      child: BlocBuilder<FamilyCubit, FamilyState>(
        buildWhen: (a, b) => a.status != b.status || (a.snapshot == null) != (b.snapshot == null),
        builder: (context, state) {
          if (state.snapshot == null) {
            return state.status == FamilyStatus.error
                ? ConnectionErrorView(
                    message: state.failure?.message ?? '',
                    serverAddress: widget.serverAddress,
                    onRetry: context.read<FamilyCubit>().load,
                  )
                : const LoadingView();
          }
          // 토스트·흔들기 막대처럼 레이아웃 바깥에 뜨는 글자도 테마 글꼴을 쓰도록 Material로 감쌉니다.
          return Material(
            type: MaterialType.transparency,
            child: ShakeWatcher(
              child: Stack(
                children: [
                  Positioned.fill(
                    child: AnimatedBuilder(
                      animation: _shake,
                      builder: (_, child) => Transform.translate(
                        offset: Offset(_shakeOffset(_shake.value), 0),
                        child: Transform.rotate(angle: _shakeOffset(_shake.value) / 400, child: child),
                      ),
                      child: MobileLayout(serverAddress: widget.serverAddress),
                    ),
                  ),
                  const Positioned.fill(child: SosLayer()),
                  Positioned.fill(child: ToastHost(key: _toast, top: 64)),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  /// 시안의 shake 키프레임 (0.45초 × 2회)을 흉내낸 좌우 흔들림.
  static double _shakeOffset(double t) {
    if (t == 0 || t == 1) return 0;
    final damp = 1 - t * .5;
    return math.sin(t * math.pi * 8) * 10 * damp;
  }
}

/// SOS 동결 완료 화면 (ShellState.sosMemberId가 있을 때).
class SosLayer extends StatelessWidget {
  const SosLayer({super.key});

  @override
  Widget build(BuildContext context) {
    final memberId = context.select((ShellCubit s) => s.state.sosMemberId);
    if (memberId == null) return const SizedBox.shrink();
    return BlocBuilder<FamilyCubit, FamilyState>(
      builder: (context, state) {
        final m = state.snapshot?.memberOrNull(memberId);
        if (m == null) return const SizedBox.shrink();
        final shell = context.read<ShellCubit>();
        return PopScope(
          canPop: false,
          onPopInvokedWithResult: (_, _) => shell.closeSos(),
          child: SosOverlay(
            member: m,
            guardianName: state.data.guardian.name,
            now: context.read<FamilyCubit>().now,
            onCallGuardian: () {
              shell.closeSos();
              AppLinks.openCall(shell, peer: 'guardian');
            },
            onClose: shell.closeSos,
          ),
        );
      },
    );
  }
}
