import 'package:core_api/core_api.dart';
import 'package:core_family/core_family.dart';
import 'package:core_shell/core_shell.dart';
import 'package:core_ui/core_ui.dart';
import 'package:feature_guardian/feature_guardian.dart';
import 'package:feature_call/feature_call.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../shell/layouts.dart';
import '../shell/scenarios.dart';
import '../shell/shake_watcher.dart';
import 'member_widgets.dart';
import 'settings_sheets.dart';

/// 설정: 시연 사용자, (어르신) SOS·보호자, 쉬운 화면·큰 글씨·고대비·음성 안내·흔들기 SOS·잔액 숨기기,
/// 서버 연결과 연동 기록. 시안의 하단 메뉴에 없는 기능을 여기에 모읍니다.
class SettingsView extends StatefulWidget {
  final String serverAddress;
  const SettingsView({super.key, required this.serverAddress});

  @override
  State<SettingsView> createState() => _SettingsViewState();
}

class _SettingsViewState extends State<SettingsView> {
  List<IntegrationLogEntry>? _logs;
  bool _loadingLogs = false;

  @override
  void initState() {
    super.initState();
    _loadLogs();
  }

  Future<void> _loadLogs() async {
    setState(() => _loadingLogs = true);
    try {
      final logs = await context.read<FamilyCubit>().integrationLogs(limit: 8);
      if (mounted) setState(() => _logs = logs);
    } on ApiException {
      if (mounted) setState(() => _logs = const []);
    } finally {
      if (mounted) setState(() => _loadingLogs = false);
    }
  }

  Future<void> _reset() async {
    final shell = context.read<ShellCubit>();
    try {
      await context.read<FamilyCubit>().resetDemo();
      shell.reset();
      shell.say('처음 상태로 되돌렸어요');
    } on ApiException catch (e) {
      shell.say(e.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    final shell = context.read<ShellCubit>();
    final prefs = context.select((ShellCubit s) => s.state.prefs);
    final persona = context.select((ShellCubit s) => s.state.persona);
    final activeMemberId = persona.memberId ?? 'senior';
    final snap = context.select((FamilyCubit f) => f.state.snapshot);
    final feedbackAuthorId = persona.memberId ?? snap?.guardian.id ?? persona.name;
    final pairedMember = snap?.memberOrNull(activeMemberId);
    final live = context.select((FamilyCubit f) => f.state.live);
    final now = context.read<FamilyCubit>().now();

    FbSettingRow row(PrefKey key, String title, String hint, {bool divider = true}) => FbSettingRow(
      title: title,
      hint: hint,
      value: prefs[key],
      divider: divider,
      onChanged: (v) {
        if (key == PrefKey.easyMode) {
          shell.setEasyMode(v);
        } else {
          shell.setPref(key, v);
        }
        if (key == PrefKey.voice && v) shell.say('음성 안내를 켰어요');
      },
    );

    final me = persona.memberId == null ? null : snap?.memberOrNull(persona.memberId!);
    return FbView(
      children: [
        const Greeting('설정'),
        const FbCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              CardTitle('시연 사용자', desc: '이 기기에서 보여 줄 사람을 골라요'),
              PersonaSwitch(),
            ],
          ),
        ),
        // 어르신의 SOS·보호자는 시안의 홈·은행에 없어 설정에 둡니다 (아이는 안심 탭에 있습니다).
        if (me != null && !me.isChild && snap != null) ...[
          SosSlot(member: me, data: snap, inCard: true),
          GuardianCard(member: me, data: snap),
        ],
        if (persona == Persona.guardian && snap?.guardian.banking != null)
          FbCard(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 6),
            child: FbListRow(
              leading: const TxLogo(icon: FbIcons.bank, blue: true),
              title: const Text('내 계좌'),
              subtitle: '보호자 본인 잔액·송금·결제',
              chevron: true,
              onTap: () => shell.switchTab(AppTab.bank),
            ),
          ),
        if (context.read<SipPhone?>() != null)
          FamilyContactsCard(contacts: familyContacts(context.read<FamilyCubit>().state.data)..remove(persona.name)),
        FbCard(
          padding: const EdgeInsets.symmetric(horizontal: 21.6, vertical: 6.4),
          child: Column(
            children: [
              row(PrefKey.easyMode, '쉬운 화면', '큰 버튼과 꼭 필요한 메뉴만 한눈에 보여줘요', divider: false),
              row(PrefKey.largeText, '큰 글씨', '글자와 버튼을 더 크게 보여줘요'),
              row(PrefKey.highContrast, '고대비 모드', '글자와 테두리를 더 진하게 보여줘요'),
              row(PrefKey.voice, '음성 안내', '중요한 안내를 소리로 읽어줘요'),
              row(PrefKey.sound, '경고음', '위험 경고가 뜰 때 짧은 경고음을 울려요'),
              row(PrefKey.haptics, '진동', '경고나 확인이 필요할 때 진동으로 알려요'),
              row(
                PrefKey.shake,
                '흔들어서 SOS',
                motionSupported ? '휴대폰을 3초 동안 세게 흔들면 바로 동결돼요 (2.5g 이상)' : '이 기기는 흔들기 감지를 지원하지 않아요 · 휴대폰에서 써 보세요',
              ),
              row(PrefKey.hideBalance, '잔액 숨기기', '다른 사람에게 금액이 보이지 않아요'),
              row(PrefKey.externalPhone, '외부 상대 전화기 역할', '이 기기의 전화·문자 앱이 외부 상대(counterpart)로 동작해요'),
            ],
          ),
        ),
        FbCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const CardTitle('도움말 · 의견 보내기'),
              FbListRow(
                leading: const TxLogo(icon: FbIcons.sparkle, blue: true),
                title: const Text('사용 방법'),
                subtitle: '위험 문자 경고 · 거래 보류 · SOS 안내 3장을 살펴봐요',
                chevron: true,
                onTap: () => openHowToUseSheet(context),
              ),
              FbListRow(
                leading: const TxLogo(icon: Icons.feedback_outlined, blue: true),
                title: const Text('불편한 점 보내기'),
                subtitle: '버튼 선택과 한 줄 의견으로 불편한 점을 알려 주세요',
                chevron: true,
                onTap: () => openFeedbackSheet(context, memberId: feedbackAuthorId),
              ),
            ],
          ),
        ),
        FbCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const CardTitle('보호자 연결'),
              FbListRow(
                leading: const TxLogo(icon: FbIcons.qr, blue: true),
                title: const Text('보호자 연결 다시 해 보기'),
                subtitle: (pairedMember?.isPaired ?? false)
                    ? '연결됨 · 동의 ${formatWhen(pairedMember!.consentAt!, now)} · QR 또는 코드로 다시 연결해요'
                    : 'QR 코드 또는 연결 코드로 보호자와 연결하고 동의해요',
                chevron: true,
                onTap: () => openPairingSheet(context, initialMemberId: activeMemberId),
              ),
            ],
          ),
        ),
        FbCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const CardTitle('바로 시연해 보기'),
              for (final s in Scenario.values)
                FbListRow(
                  leading: const TxLogo(icon: FbIcons.sparkle, blue: true),
                  title: Text(s.label),
                  chevron: true,
                  onTap: () => runScenario(context, s),
                ),
              FbListRow(
                leading: const TxLogo(icon: FbIcons.reset, blue: true),
                title: const Text('처음 상태로 되돌리기'),
                chevron: true,
                onTap: _reset,
              ),
            ],
          ),
        ),
        FbCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ListHead('서버 연동 기록', action: _loadingLogs ? null : '새로고침', onAction: _loadLogs),
              Row(
                children: [
                  Icon(live ? FbIcons.cloud : FbIcons.cloudOff, size: 16, color: live ? c.blue : c.redStrong),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '${widget.serverAddress} · ${live ? '실시간 연결됨' : '실시간 연결 끊김 (3초마다 새로고침)'}',
                      style: FbText.small(c),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              if (_logs == null)
                const Padding(padding: EdgeInsets.all(16), child: Center(child: CircularProgressIndicator(strokeWidth: 2)))
              else if (_logs!.isEmpty)
                const EmptyText('아직 연동 기록이 없어요')
              else
                for (final l in _logs!)
                  FbListRow(
                    leading: TxLogo(text: _channelShort(l.channel), blue: l.channel == 'OPEN_BANKING'),
                    // 문자 본문·통화 대본은 문자·전화 앱의 몫이라 여기에는 보내고 건 사실만 보여 줍니다.
                    title: Text(switch (l.channel) {
                      'SMS' => '문자를 보냈어요',
                      'ARS' => 'ARS 확인 전화를 걸었어요',
                      _ => l.message,
                    }, maxLines: 2),
                    subtitle: '${_channelName(l.channel)} · ${l.action} · ${formatWhen(l.at, now)}',
                  ),
              const SizedBox(height: 4),
              Text('오픈뱅킹·FCM·SMS는 모의 연동이에요. 서버에 Asterisk를 연결하면 SOS 문자는 보호자 앱으로 보내요.', style: FbText.small(c)),
            ],
          ),
        ),
        Center(
          child: FbTextButton(
            '오픈소스 라이선스',
            onPressed: () => showLicensePage(context: context, applicationName: '핑거벨', applicationVersion: '1.0.0'),
          ),
        ),
        Text(
          '가상 데이터를 쓰는 경진대회 시연용 앱입니다.\n실제 은행·금융 서비스와 연결되지 않습니다.',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 11.5, height: 1.7, color: c.faint),
        ),
      ],
    );
  }

  static String _channelShort(String ch) => switch (ch) {
    'OPEN_BANKING' => '은',
    'FCM' => '푸',
    'SMS' => '문',
    'LLM' => 'AI',
    'STT' => '음',
    _ => '?',
  };

  static String _channelName(String ch) => switch (ch) {
    'OPEN_BANKING' => '오픈뱅킹',
    'FCM' => '푸시',
    'SMS' => '문자',
    'LLM' => 'AI 판정',
    'STT' => '음성인식',
    _ => ch,
  };
}
