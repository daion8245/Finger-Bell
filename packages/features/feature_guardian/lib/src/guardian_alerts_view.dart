import 'package:core_family/core_family.dart';
import 'package:core_shell/core_shell.dart';
import 'package:core_ui/core_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import 'alert_row.dart';
import 'incident_summary_sheet.dart';

/// 가족 알림 전체 목록 (기획서 5.8). 지난 위험 기록은 기록 탭([GuardianRecordsView])에 있습니다.
class GuardianAlertsView extends StatelessWidget {
  final FamilySnapshot data;
  final ValueChanged<Member>? onCallMember;

  const GuardianAlertsView({super.key, required this.data, this.onCallMember});

  @override
  Widget build(BuildContext context) {
    final filter = context.select((ShellCubit s) => s.state.alertFilter);
    final now = context.read<FamilyCubit>().now();
    final alerts = data.alerts
        .where((a) => filter != 'pending' || a.status == 'pending' || a.status == 'reconfirm')
        .toList();
    return FbView(
      children: [
        const Greeting('가족 알림'),
        FbFilterChips(
          items: const [('all', '전체'), ('pending', '확인 필요')],
          active: filter == 'pending' ? 'pending' : 'all',
          onSelected: context.read<ShellCubit>().setAlertFilter,
        ),
        FbCard.list(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: alerts.isEmpty
                ? const [EmptyText('확인할 알림이 없어요')]
                : [for (final a in alerts) AlertRow(alert: a, data: data, now: now)],
          ),
        ),
      ],
    );
  }
}

/// 위험 기록 (Figma 4단계 "위험 기록"): 날짜별 사건 카드. 단계·조치 꼬리표, 누가 무엇을 했는지 한 줄.
class GuardianRecordsView extends StatelessWidget {
  final FamilySnapshot data;
  final ValueChanged<Member>? onCallMember;

  const GuardianRecordsView({super.key, required this.data, this.onCallMember});

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    final family = context.read<FamilyCubit>();
    final incidents = [...data.incidents]..sort((a, b) => b.startedAt.compareTo(a.startedAt));
    return FbView(
      children: [
        const Greeting('위험 기록'),
        Text('날짜별로 보호 내역을 확인해요.', style: FbText.hint(c)),
        if (incidents.isEmpty) const FbCard(child: EmptyText('지난 위험 기록이 없어요')),
        for (final inc in incidents)
          _RecordCard(
            key: ValueKey('record-${inc.id}'),
            incident: inc,
            member: data.memberOrNull(inc.memberId),
            onTap: () => openIncidentSummarySheet(
              context,
              incidentId: inc.id,
              initialIncident: inc,
              member: data.memberOrNull(inc.memberId),
              now: family.now,
              onCallMember: onCallMember,
            ),
          ),
      ],
    );
  }
}

class _RecordCard extends StatelessWidget {
  final Incident incident;
  final Member? member;
  final VoidCallback onTap;

  const _RecordCard({super.key, required this.incident, required this.member, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    final inc = incident;
    final kinds = {for (final i in inc.items) i.kind};
    // 단계: 보류까지 갔으면 위험, 금융 행동·판정이 있었으면 주의, 아니면 낮음.
    final (level, levelBg, levelFg) = kinds.contains('hold')
        ? ('위험', c.redSoft, c.redStrong)
        : kinds.contains('action') || kinds.contains('judgment')
        ? ('주의', c.warningSoft, c.warningStrong)
        : ('낮음', c.tealSoft, c.tealStrong);
    final outcome = inc.isOpen
        ? '진행 중'
        : inc.endedBy == 'guardian'
        ? '보호자 해제'
        : '시간 종료';
    final items = [...inc.items]..sort((a, b) => a.at.compareTo(b.at));
    final action = items.where((i) => i.kind == 'action').firstOrNull ?? items.firstOrNull;
    final last = items.where((i) => i.kind == 'guardian').lastOrNull;
    return Semantics(
      button: true,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(16),
        child: FbCard(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(formatDate(inc.startedAt), style: FbText.small(c)),
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                children: [
                  FbPill(level, background: levelBg, foreground: levelFg),
                  FbPill(outcome, background: c.soft, foreground: c.ink2),
                ],
              ),
              const SizedBox(height: 10),
              Text(
                '${member?.relationLabel ?? inc.memberId} · ${action?.summary ?? '주의 모드 사건'}',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, height: 1.4, color: c.ink),
              ),
              const SizedBox(height: 4),
              Text(last?.summary ?? '근거 ${items.length}건 · 눌러서 자세히 보기', style: FbText.small(c)),
            ],
          ),
        ),
      ),
    );
  }
}
