import 'package:core_family/core_family.dart';
import 'package:core_ui/core_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import 'guardian_actions.dart';
import 'incident_summary_sheet.dart';

/// 보호자 홈 카드. 거래 보류는 [HoldAlertCard](Figma "보호자 알림"), 그 밖의 요청은 [승인]/[거절]을 받습니다.
class RequestCard extends StatefulWidget {
  final ApprovalRequest request;
  final FamilySnapshot data;
  final DateTime Function() now;
  final ValueChanged<Member>? onCallMember;

  const RequestCard({
    super.key,
    required this.request,
    required this.data,
    required this.now,
    this.onCallMember,
  });

  @override
  State<RequestCard> createState() => _RequestCardState();
}

class _RequestCardState extends State<RequestCard> {
  String? _busy; // 'approve' / 'reject'

  Future<void> _decide(bool approve) async {
    setState(() => _busy = approve ? 'approve' : 'reject');
    await decideRequest(context, widget.request.id, approve: approve);
    if (mounted) setState(() => _busy = null);
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.request;
    if (r.isHold) {
      return HoldAlertCard(request: r, data: widget.data, now: widget.now, onCallMember: widget.onCallMember);
    }
    final c = context.fb;
    final m = widget.data.memberOrNull(r.memberId);
    final risk = r.risk;
    return FbCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '${m?.label ?? ''}님의 요청 · ${formatWhen(r.createdAt, widget.now())}',
            style: TextStyle(fontSize: 13.6, fontWeight: FontWeight.w600, color: c.muted),
          ),
          const SizedBox(height: 5.6),
          Text(r.amount > 0 ? won(r.amount) : r.title, style: FbText.bigAmount(c)),
          const SizedBox(height: 2.4),
          Text(r.amount > 0 ? '${r.title} · ${r.detail}' : r.detail, style: TextStyle(fontSize: 13.8, color: c.ink2)),
          const SizedBox(height: 16),
          if (risk != null) ...[
            RiskLevelMeter(level: risk.level.index),
            const SizedBox(height: 10),
            RiskBox(
              title: 'AI 위험도 ${risk.score}점 · ${risk.level.label}',
              danger: !risk.isSafe,
              items: [for (final s in risk.signals) s.label],
            ),
            const SizedBox(height: 12),
          ],
          if (r.expiresAt != null)
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Icon(FbIcons.bell, size: 15, color: c.muted),
                const SizedBox(width: 5),
                Text('앱 알림 · 남은 시간 ', style: FbText.small(c)),
                CountdownText(
                  until: r.expiresAt!,
                  now: widget.now,
                  format: formatMinSec,
                  style: FbText.small(c).copyWith(fontWeight: FontWeight.w800, color: c.ink2),
                ),
              ],
            ),
          const SizedBox(height: 14),
          FbButtonRow(
            children: [
              FbButton.gray('거절', busy: _busy == 'reject', onPressed: _busy == null ? () => _decide(false) : null),
              FbButton('승인', busy: _busy == 'approve', onPressed: _busy == null ? () => _decide(true) : null),
            ],
          ),
        ],
      ),
    );
  }
}

/// Figma "보호자 알림": 왼쪽 남보라 띠의 분홍 카드(위험 알림 · 보류 · 큰 남은 시간), [근거 보기], 통화 안내.
/// 해제·연장은 근거 화면에서 합니다.
class HoldAlertCard extends StatelessWidget {
  final ApprovalRequest request;
  final FamilySnapshot data;
  final DateTime Function() now;
  final ValueChanged<Member>? onCallMember;

  const HoldAlertCard({super.key, required this.request, required this.data, required this.now, this.onCallMember});

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    final r = request;
    final m = data.memberOrNull(r.memberId);
    final rel = m?.relationLabel ?? '';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FbAccentCard(
          color: c.redSoft,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  ExcludeSemantics(child: Icon(Icons.verified_user_outlined, size: 16, color: c.blue)),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text('핑거벨 · 위험 알림', style: TextStyle(fontSize: 13.2, fontWeight: FontWeight.w700, color: c.blue)),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Semantics(
                header: true,
                child: Text(
                  '$rel ${r.title} 시도가 보류됐어요',
                  style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800, height: 1.35, letterSpacing: -.5, color: c.ink),
                ),
              ),
              const SizedBox(height: 12),
              if (r.isReconfirm)
                Text('본인 재확인 대기 중', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: c.redStrong))
              else if (r.expiresAt != null)
                Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text('남은 시간  ', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: c.redStrong)),
                    CountdownText(
                      until: r.expiresAt!,
                      now: now,
                      format: formatMinSec,
                      style: TextStyle(fontSize: 34, fontWeight: FontWeight.w800, letterSpacing: -1, color: c.redStrong),
                    ),
                  ],
                ),
              const SizedBox(height: 12),
              Text(
                r.amount > 0 ? '${r.title} · ${won(r.amount)}' : r.title,
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: c.ink),
              ),
              const SizedBox(height: 4),
              Text('${m?.label ?? ''} · ${formatWhen(r.createdAt, now())} 알림', style: FbText.small(c)),
            ],
          ),
        ),
        const SizedBox(height: 12),
        FbButton(
          '근거 보기',
          onPressed: () => openHoldEvidenceSheet(context, request: r, now: now, onCallMember: onCallMember),
        ),
        const SizedBox(height: 12),
        _NoteBox('먼저 ${josa(rel, '과', '와')} 통화해 주세요.\n확인 후 해제하거나 연장할 수 있어요.'),
      ],
    );
  }
}

class _NoteBox extends StatelessWidget {
  final String text;
  final bool danger;
  const _NoteBox(this.text, {this.danger = false});

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: danger ? c.redSoft : c.blueSoft,
        borderRadius: BorderRadius.circular(14),
        border: c.cardBorder != null ? Border.all(color: c.cardBorder!, width: 2) : null,
      ),
      child: Text(text, style: TextStyle(fontSize: 15.5, height: 1.5, fontWeight: FontWeight.w700, color: c.ink)),
    );
  }
}

/// 근거 화면 (Figma 4단계 "근거"): 위험 꼬리표, 문자·통화·금융 행동·답변 근거 카드, 쉬운 설명, 통화·해제·연장.
Future<void> openHoldEvidenceSheet(
  BuildContext context, {
  required ApprovalRequest request,
  required DateTime Function() now,
  ValueChanged<Member>? onCallMember,
}) => showFbSheet<void>(
  context,
  builder: (_) => _HoldEvidenceSheet(requestId: request.id, initial: request, now: now, onCallMember: onCallMember),
);

const _evidenceKinds = {'sms', 'call', 'action', 'answer'};

String _evidenceTitle(String kind) => switch (kind) {
  'sms' => '위험 문자',
  'call' => '위험 통화',
  'action' => '금융 행동',
  _ => '확인 질문 답변',
};

class _HoldEvidenceSheet extends StatefulWidget {
  final String requestId;
  final ApprovalRequest initial;
  final DateTime Function() now;
  final ValueChanged<Member>? onCallMember;

  const _HoldEvidenceSheet({required this.requestId, required this.initial, required this.now, this.onCallMember});

  @override
  State<_HoldEvidenceSheet> createState() => _HoldEvidenceSheetState();
}

class _HoldEvidenceSheetState extends State<_HoldEvidenceSheet> {
  bool _busy = false;

  Future<void> _run(Future<void> Function() action) async {
    setState(() => _busy = true);
    await action();
    if (!mounted) return;
    setState(() => _busy = false);
    Navigator.of(context).maybePop();
  }

  /// 보류 관리 (Figma 4단계 확인창): [보류 해제(바로 진행)] / [30분 연장] / 닫기.
  Future<void> _manage(ApprovalRequest r, String rel) async {
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) {
        final c = ctx.fb;
        return AlertDialog(
          icon: ExcludeSemantics(child: Icon(Icons.verified_user_outlined, color: c.blue, size: 26)),
          title: Text(
            '$rel ${josa(r.title, '을', '를')}\n어떻게 할까요?',
            textAlign: TextAlign.start,
            style: TextStyle(fontSize: 21, fontWeight: FontWeight.w800, height: 1.35, color: c.ink),
          ),
          actions: [
            SizedBox(
              width: double.maxFinite,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  FbButton('보류 해제(바로 진행)', onPressed: () => Navigator.of(ctx).pop('approve')),
                  const SizedBox(height: 8),
                  FbButton.gray('30분 연장', onPressed: () => Navigator.of(ctx).pop('extend')),
                  const SizedBox(height: 4),
                  FbTextButton('닫기', color: c.blue, fontSize: 16, onPressed: () => Navigator.of(ctx).pop()),
                  const SizedBox(height: 4),
                  Text('응답이 없으면 30분 뒤 본인이 한 번 더 확인해야 진행돼요', style: FbText.small(c)),
                ],
              ),
            ),
          ],
        );
      },
    );
    if (!mounted) return;
    if (choice == 'approve') await _run(() => decideRequest(context, r.id, approve: true));
    if (choice == 'extend') await _run(() => extendHoldRequest(context, r.id));
  }

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    final data = context.select((FamilyCubit f) => f.state.snapshot);
    final r = data?.requests.where((x) => x.id == widget.requestId).firstOrNull ?? widget.initial;
    final m = data?.memberOrNull(r.memberId);
    final rel = m?.relationLabel ?? '';
    final incident = data?.incidentOrNull(r.incidentId);
    final now = widget.now();
    final items = [
      for (final i in [...?incident?.items]..sort((a, b) => a.at.compareTo(b.at)))
        if (_evidenceKinds.contains(i.kind)) ('${formatWhen(i.at, now)} ${_evidenceTitle(i.kind)}', i.summary),
    ];
    final signals = [for (final s in r.risk?.signals ?? const <RiskSignal>[]) (s.label, '')];
    final level = r.risk?.level;
    final danger = level == null || !r.risk!.isSafe;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SheetHead(title: '위험 근거'),
        Row(
          children: [
            FbPill(
              level?.label ?? '위험',
              background: danger ? c.redSoft : c.soft,
              foreground: danger ? c.redStrong : c.ink2,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text('$rel · ${r.title}', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: c.ink)),
            ),
          ],
        ),
        const SizedBox(height: 12),
        for (final (title, sub) in items.isNotEmpty ? items : signals) ...[
          _EvidenceCard(title: title, sub: sub),
          const SizedBox(height: 8),
        ],
        const SizedBox(height: 4),
        _NoteBox(r.easyExplanation, danger: true),
        const SizedBox(height: 16),
        if (incident != null) ...[
          FbTextButton(
            '전체 기록 보기',
            color: c.blue,
            onPressed: () => openIncidentSummarySheet(
              context,
              incidentId: incident.id,
              initialIncident: incident,
              member: m,
              now: widget.now,
              onCallMember: widget.onCallMember,
            ),
          ),
          const SizedBox(height: 4),
        ],
        if (m != null && widget.onCallMember != null) ...[
          FbButton(
            '${josa(rel, '과', '와')} 통화하기',
            icon: FbIcons.phone,
            onPressed: () {
              Navigator.of(context).pop();
              widget.onCallMember!(m);
            },
          ),
          const SizedBox(height: 8),
        ],
        if (r.isActive)
          FbButtonRow(
            children: [
              FbButton.gray('해제', busy: _busy, onPressed: _busy ? null : () => _manage(r, rel)),
              FbButton.gray('연장', busy: _busy, onPressed: _busy ? null : () => _run(() => extendHoldRequest(context, r.id))),
            ],
          )
        else
          FbButton.gray('닫기', onPressed: () => Navigator.of(context).maybePop()),
      ],
    );
  }
}

class _EvidenceCard extends StatelessWidget {
  final String title;
  final String sub;
  const _EvidenceCard({required this.title, required this.sub});

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    return FbCard(
      padding: const EdgeInsets.all(14),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 30,
            height: 30,
            decoration: BoxDecoration(color: c.blueSoft, shape: BoxShape.circle),
            child: Icon(Icons.verified_user_outlined, size: 16, color: c.blue),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w800, color: c.ink)),
                if (sub.isNotEmpty) Text(sub, style: FbText.small(c)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
