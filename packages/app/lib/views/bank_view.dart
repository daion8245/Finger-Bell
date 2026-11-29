import 'package:core_family/core_family.dart';
import 'package:core_shell/core_shell.dart';
import 'package:core_ui/core_ui.dart';
import 'package:feature_payment/feature_payment.dart';
import 'package:feature_transfer/feature_transfer.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../app_links.dart';
import 'banking_sheets.dart';
import 'member_widgets.dart';

/// 은행 탭 (Figma "금융 · 가상 은행 홈"): 주의 모드 꼬리표, 남보라 입출금 통장 카드,
/// 보유 총 자산, 적금·대출 줄, 최근 거래내역.
class BankView extends StatelessWidget {
  final Member member;

  const BankView({super.key, required this.member});

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    final m = member;
    final shell = context.read<ShellCubit>();
    final now = context.read<FamilyCubit>().now;
    final hidden = context.select((ShellCubit s) => s.state.prefs.hideBalance);
    final active = [for (final a in m.accounts) if (a.isActive) a];
    final total = active.fold<int>(0, (s, a) => s + a.balance);
    final savings = [for (final a in active) if (a.isSavings) a];
    final products = [
      for (final a in savings)
        _ProductRow(
          glyph: '₩',
          label: a.name,
          value: wonOrHidden(a.balance, hidden: hidden),
          action: '상세',
          onTap: () => openSavingsDetailSheet(context, m.id, a.id),
        ),
      if (!m.isChild)
        _ProductRow(
          glyph: '%',
          label: '대출',
          value: '한도 조회 및 신청',
          action: '조회',
          onTap: () => openLoanSheet(context, m.id),
        ),
    ];
    return FbView(
      children: [
        if (m.cautionMode) CautionModePill(member: m, now: now),
        _AccountHero(member: m),
        Semantics(
          button: true,
          label: '보유 총 자산 ${hidden ? '숨김' : won(total)} · 계좌 조회',
          onTap: () => openAccountsSheet(context, m.id),
          excludeSemantics: true,
          child: InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () => openAccountsSheet(context, m.id),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 44),
              child: Row(
                children: [
                  Icon(FbIcons.info, size: 16, color: c.blue),
                  const SizedBox(width: 6),
                  Flexible(child: Text('보유 총 자산 ${wonOrHidden(total, hidden: hidden)}', style: FbText.small(c))),
                  Icon(FbIcons.chevron, size: 18, color: c.muted),
                ],
              ),
            ),
          ),
        ),
        if (products.isNotEmpty)
          FbCard(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            child: Column(
              children: [
                for (var i = 0; i < products.length; i++) ...[
                  if (i > 0) Divider(height: 1, color: c.line),
                  products[i],
                ],
              ],
            ),
          ),
        SectionTitle(m.isChild ? '용돈 내역' : '최근 거래내역', onTap: () => shell.switchTab(AppTab.history)),
        RecentTxList(member: m),
        Text('가상 은행 · 실제 금융거래는 없어요', style: FbText.small(c)),
      ],
    );
  }
}

/// 남보라 입출금 통장 카드: 통장 이름, 금액 숨김, 잔액, [송금] [결제].
class _AccountHero extends StatelessWidget {
  final Member member;
  const _AccountHero({required this.member});

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    final m = member;
    final shell = context.read<ShellCubit>();
    final hidden = context.select((ShellCubit s) => s.state.prefs.hideBalance);
    void send() => openTransferSheet(context, m.id, onCallGuardian: () => AppLinks.openCall(shell, peer: 'guardian'));
    void pay() => openPaySheet(context, m.id);
    final actions = m.isChild ? [('결제', pay), ('보내기', send)] : [('송금', send), ('결제', pay)];
    const white = Colors.white;
    return Container(
      padding: const EdgeInsets.fromLTRB(20, 12, 12, 12),
      decoration: BoxDecoration(
        color: c.blue,
        borderRadius: BorderRadius.circular(20),
        border: c.cardBorder != null ? Border.all(color: c.cardBorder!, width: 2) : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  m.isChild ? '쓸 수 있는 돈' : m.account.name,
                  style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: white),
                ),
              ),
              _HeroButton(
                label: hidden ? '금액보기' : '금액숨김',
                filled: false,
                onTap: () => shell.togglePref(PrefKey.hideBalance),
              ),
            ],
          ),
          Row(
            children: [
              Expanded(
                child: Semantics(
                  label: hidden ? '잔액 숨김' : '잔액 ${won(m.balance)}',
                  excludeSemantics: true,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(
                      wonOrHidden(m.balance, hidden: hidden),
                      style: FbText.balance(c).copyWith(color: white, fontSize: 28),
                    ),
                  ),
                ),
              ),
              for (final (label, onTap) in actions) _HeroButton(label: label, onTap: onTap),
            ],
          ),
        ],
      ),
    );
  }
}

/// 남보라 카드 위의 작은 버튼. 보이는 모양은 작아도 누르는 영역은 57dp입니다.
class _HeroButton extends StatelessWidget {
  final String label;
  final VoidCallback onTap;
  final bool filled;

  const _HeroButton({required this.label, required this.onTap, this.filled = true});

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: label,
      onTap: onTap,
      excludeSemantics: true,
      child: InkResponse(
        onTap: onTap,
        radius: 30,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 57, minHeight: 57),
          child: Center(
            child: Container(
              padding: EdgeInsets.symmetric(horizontal: filled ? 12 : 4, vertical: 6),
              decoration: filled
                  ? BoxDecoration(color: Colors.white.withValues(alpha: .22), borderRadius: BorderRadius.circular(99))
                  : null,
              child: Text(
                label,
                style: TextStyle(
                  fontSize: filled ? 14 : 12.6,
                  fontWeight: FontWeight.w700,
                  color: filled ? Colors.white : Colors.white.withValues(alpha: .85),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 적금·대출 한 줄: 동그란 아이콘, 작은 이름과 굵은 값, 오른쪽 [상세]/[조회].
class _ProductRow extends StatelessWidget {
  final String glyph;
  final String label;
  final String value;
  final String action;
  final VoidCallback onTap;

  const _ProductRow({required this.glyph, required this.label, required this.value, required this.action, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    return Semantics(
      button: true,
      label: '$label $value $action',
      onTap: onTap,
      excludeSemantics: true,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 66),
          child: Row(
            children: [
              Container(
                width: 36,
                height: 36,
                alignment: Alignment.center,
                decoration: BoxDecoration(color: c.blueSoft, shape: BoxShape.circle),
                child: ExcludeSemantics(
                  child: Text(glyph, style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: c.blue)),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(label, style: FbText.small(c)),
                    Text(value, style: FbText.rowTitle(c).copyWith(fontWeight: FontWeight.w700)),
                  ],
                ),
              ),
              FbPill(action),
            ],
          ),
        ),
      ),
    );
  }
}

/// 적금 상세 시트 (Figma "금융 · 행복 적금 상세"): 잔액, 만기일·약정 이율, 해지 안내, [적금 해지].
Future<void> openSavingsDetailSheet(BuildContext context, String memberId, String accountId) => showFbSheet<void>(
  context,
  builder: (_) => _SavingsDetailSheet(memberId: memberId, accountId: accountId),
);

class _SavingsDetailSheet extends StatelessWidget {
  final String memberId;
  final String accountId;

  const _SavingsDetailSheet({required this.memberId, required this.accountId});

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    final hidden = context.select((ShellCubit s) => s.state.prefs.hideBalance);
    final acct = context.select(
      (FamilyCubit f) => f.state.snapshot?.memberOrNull(memberId)?.accounts.where((a) => a.id == accountId).firstOrNull,
    );
    if (acct == null) return const EmptyText('계좌를 찾을 수 없어요');
    final label = TextStyle(fontSize: 14, color: c.muted);
    final value = TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: c.ink);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SheetHead(title: acct.name),
        Text(wonOrHidden(acct.balance, hidden: hidden), style: FbText.balance(c)),
        const SizedBox(height: 16),
        FbCard(
          color: c.soft,
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (acct.maturityDate != null) ...[
                Text('만기일', style: label),
                Text(formatDate(acct.maturityDate!), style: value),
                const SizedBox(height: 10),
              ],
              Text('약정 이율', style: label),
              Text('연 ${acct.interestRate.toStringAsFixed(1)}%', style: value),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(color: c.blueSoft, borderRadius: BorderRadius.circular(14)),
          child: Text(
            '만기 전에 해지하면\n받는 이자가 줄어들 수 있어요.',
            style: TextStyle(fontSize: 15.5, height: 1.5, fontWeight: FontWeight.w700, color: c.ink),
          ),
        ),
        const SizedBox(height: 16),
        FbButton(
          '적금 해지',
          variant: FbButtonVariant.red,
          onPressed: () {
            Navigator.of(context).pop();
            openSavingsCancelSheet(context, memberId, accountId);
          },
        ),
      ],
    );
  }
}
