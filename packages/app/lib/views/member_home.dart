import 'package:core_family/core_family.dart';
import 'package:core_shell/core_shell.dart';
import 'package:core_ui/core_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../app_links.dart';
import 'easy_home.dart';
import 'member_widgets.dart';

/// 어르신 일반 홈 (Figma 1단계 "핑거벨 홈"): 주의 모드 카드, 보류 카드, 현재 잔액, 최근 거래.
/// 송금·적금·대출은 은행 탭, SOS·보호자는 설정에 있습니다. 문자·전화는 별도 앱입니다.
class SeniorHome extends StatelessWidget {
  final Member member;
  final FamilySnapshot data;

  const SeniorHome({super.key, required this.member, required this.data});

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    final now = context.read<FamilyCubit>().now;
    final shell = context.read<ShellCubit>();
    final prompted = context.select((ShellCubit s) => s.state.prefs.easyModePrompted);
    final hidden = context.select((ShellCubit s) => s.state.prefs.hideBalance);
    return FbView(
      children: [
        if (!prompted) const EasyModePromptCard(),
        // SOS 버튼은 설정에 있지만, 동결 중이면 해제 요청 카드를 홈 맨 위에 보여 줍니다.
        if (member.isFrozen) SosSlot(member: member, data: data),
        if (member.cautionMode) CautionModeCard(member: member, now: now),
        for (final r in data.pending(member.id))
          if (r.isHold) MemberHoldCard(key: ValueKey('hold-${r.id}'), request: r, member: member, now: now),
        FbCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('${member.account.name} · 현재 잔액', style: FbText.label(c)),
              const SizedBox(height: 6),
              Semantics(
                label: hidden ? '잔액 숨김' : '현재 잔액 ${won(member.balance)}',
                excludeSemantics: true,
                child: Text(wonOrHidden(member.balance, hidden: hidden), style: FbText.balance(c)),
              ),
            ],
          ),
        ),
        // 시안의 "오늘" 꼬리표는 목록이 오늘 거래만은 아니어서 뺐습니다.
        const SectionTitle('최근 거래'),
        RecentTxList(member: member),
        FraudHelpButton(
          guardianName: data.guardian.name,
          onCallGuardian: () => AppLinks.openCall(shell, peer: 'guardian'),
        ),
      ],
    );
  }
}

/// 아이 홈: 쓸 수 있는 돈, 오늘 쓴 돈, 지금 안심 모드, 주의 모드·보류 표시.
class ChildHome extends StatelessWidget {
  final Member member;
  final FamilySnapshot data;

  const ChildHome({super.key, required this.member, required this.data});

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    final m = member;
    final now = context.read<FamilyCubit>().now;
    final caution = m.cautionMode ? CautionModeCard(member: m, now: now) : null;
    final holds = [
      for (final r in data.pending(m.id))
        if (r.isHold) MemberHoldCard(key: ValueKey('hold-${r.id}'), request: r, member: m, now: now),
    ];
    final mode = data.mode(m.mode);
    final spent = Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Transform.translate(
        offset: const Offset(0, -8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(child: Text('오늘 쓴 돈', style: TextStyle(fontSize: 12.8, fontWeight: FontWeight.w600, color: c.muted))),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    '${formatNumber(m.spentToday)} / ${won(m.dailyLimit)}',
                    textAlign: TextAlign.end,
                    style: FbText.tabular(TextStyle(fontSize: 12.8, fontWeight: FontWeight.w600, color: c.muted)),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 7.2),
            FbRail(fraction: m.dailyLimit == 0 ? 0 : m.spentToday / m.dailyLimit, semanticLabel: '오늘 쓴 돈'),
          ],
        ),
      ),
    );
    final wallet = AccountCard(member: m, title: '쓸 수 있는 돈', extra: spent);
    final modeRow = FbRowLink(
      title: mode.label,
      subtitle: mode.desc,
      onTap: () => context.read<ShellCubit>().switchTab(AppTab.safety),
    );
    final sos = SosSlot(member: m, data: data);
    final recent = RecentCard(member: m);
    final g = data.guardian;
    final help = FraudHelpButton(
      guardianName: g.name,
      onCallGuardian: () => AppLinks.openCall(context.read<ShellCubit>(), peer: 'guardian'),
    );
    return FbView(
      children: [
        Greeting('안녕, ${m.callName}!'),
        FbSplit(
          main: [?caution, ...holds, wallet, recent, help],
          side: [sos, modeRow],
          mobile: [?caution, ...holds, wallet, modeRow, sos, recent, help],
        ),
      ],
    );
  }
}
