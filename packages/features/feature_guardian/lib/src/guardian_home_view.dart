import 'package:core_family/core_family.dart';
import 'package:core_shell/core_shell.dart';
import 'package:core_ui/core_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import 'guardian_actions.dart';
import 'incident_summary_sheet.dart';
import 'request_card.dart';

/// 보호자 홈 (Figma 4단계 "보호자 알림"): 보류 알림 카드, 승인 요청, 주의 모드 상태, 가족 상태.
/// 지난 위험 기록은 기록 탭, 전체 알림은 알림 탭에 있습니다.
class GuardianHomeView extends StatelessWidget {
  final FamilySnapshot data;

  /// 앱 안 통화로 가족에게 전화하기 콜백 (기획서 5.3, 5.8).
  final ValueChanged<Member>? onCallMember;

  const GuardianHomeView({super.key, required this.data, this.onCallMember});

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    final family = context.read<FamilyCubit>();
    final pending = data.pending();
    return FbView(
      children: [
        const Greeting('보호자 알림'),
        if (pending.isEmpty) Text('가족 모두 안전해요 · 확인할 요청이 없어요', style: FbText.hint(c)),
        for (final r in pending)
          RequestCard(key: ValueKey(r.id), request: r, data: data, now: family.now, onCallMember: onCallMember),
        for (final m in data.members)
          if (m.cautionMode)
            _GuardianCautionCard(
              key: ValueKey('caution-${m.id}'),
              member: m,
              incident: data.openIncidentFor(m.id),
              now: family.now,
              onCallMember: onCallMember,
            ),
        FbCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const ListHead('가족'),
              Text('오늘 차단 ${data.blockedToday}건 · AI 위험 판정 ${data.riskyTransfers}건', style: FbText.small(c)),
              for (final m in data.members) _FamilyRow(member: m, data: data, onCallMember: onCallMember),
            ],
          ),
        ),
      ],
    );
  }
}

class _GuardianCautionCard extends StatelessWidget {
  final Member member;
  final Incident? incident;
  final DateTime Function() now;
  final ValueChanged<Member>? onCallMember;

  const _GuardianCautionCard({
    super.key,
    required this.member,
    this.incident,
    required this.now,
    this.onCallMember,
  });

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    final inc = incident;
    // Figma 주의 모드 카드: 노란 바탕 (보류·위험은 빨강, 주의 모드는 노랑).
    return FbAccentCard(
      color: c.warningSoft,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              ExcludeSemantics(child: Icon(Icons.verified_user_outlined, size: 20, color: c.warningStrong)),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '${member.label} · 주의 모드 작동 중',
                  style: TextStyle(fontSize: 16.5, fontWeight: FontWeight.w800, color: c.ink),
                ),
              ),
              const SizedBox(width: 8),
              FbPill('24시간', background: c.warning, foreground: c.ink),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text('남은 시간 ', style: TextStyle(fontSize: 14.4, fontWeight: FontWeight.w700, color: c.warningStrong)),
              if (member.cautionUntil != null)
                CountdownText(
                  until: member.cautionUntil!,
                  now: now,
                  format: formatHourMin,
                  style: TextStyle(fontSize: 14.4, fontWeight: FontWeight.w800, color: c.warningStrong),
                ),
            ],
          ),
          if (inc != null && inc.items.isNotEmpty) ...[
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: Text(
                    '위험 근거 요약',
                    style: TextStyle(fontSize: 13.8, fontWeight: FontWeight.w800, color: c.ink),
                  ),
                ),
                FbTextButton(
                  '자세히 보기',
                  color: c.blueStrong,
                  onPressed: () => openIncidentSummarySheet(
                    context,
                    incidentId: inc.id,
                    initialIncident: inc,
                    member: member,
                    now: now,
                    onCallMember: onCallMember,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            IncidentTimeline(incident: inc, now: now(), compact: true),
          ],
          const SizedBox(height: 12.8),
          if (onCallMember != null) ...[
            FbButton(
              '${member.relationLabel}에게 전화하기',
              icon: FbIcons.phone,
              onPressed: () => onCallMember!(member),
            ),
            const SizedBox(height: 8),
          ],
          FbButton(
            '주의 모드 해제',
            variant: FbButtonVariant.white,
            onPressed: () => guardianRun(context, (f) => f.releaseCautionMode(member.id), '${member.relationLabel} 주의 모드를 해제했어요'),
          ),
        ],
      ),
    );
  }
}

class _FamilyRow extends StatelessWidget {
  final Member member;
  final FamilySnapshot data;
  final ValueChanged<Member>? onCallMember;

  const _FamilyRow({required this.member, required this.data, this.onCallMember});

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    final hidden = context.select((ShellCubit s) => s.state.prefs.hideBalance);
    final m = member;
    final detail = m.isChild ? '오늘 ${won(m.spentToday)} 사용' : '잔액 ${wonOrHidden(m.balance, hidden: hidden)}';
    final statusLabel = m.isFrozen
        ? '동결 중'
        : m.cautionMode
        ? '주의 모드'
        : '정상';
    final danger = m.isFrozen || m.cautionMode;
    final statusIcon = m.isFrozen
        ? FbIcons.lock
        : m.cautionMode
        ? FbIcons.alert
        : FbIcons.check;
    return FbListRow(
      leading: TxLogo.initial(m.name),
      title: Text(m.label),
      subtitle: '${data.mode(m.mode).label} · $detail',
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          ExcludeSemantics(child: Icon(statusIcon, size: 14, color: danger ? c.redStrong : c.muted)),
          const SizedBox(width: 4),
          Text(
            statusLabel,
            style: FbText.note(c).copyWith(color: danger ? c.redStrong : c.muted),
          ),
        ],
      ),
      chevron: true,
      onTap: () => context.read<ShellCubit>().switchTab(AppTab.safety),
    );
  }
}
