import 'package:core_api/core_api.dart';
import 'package:core_family/core_family.dart';
import 'package:core_shell/core_shell.dart';
import 'package:core_ui/core_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

/// 송금 시트를 엽니다. 동결 중이면 열지 않고 안내만 합니다.
///
/// [preview]를 주면 AI 안심 점검 단계부터 시작합니다 (시연 시나리오용).
Future<void> openTransferSheet(
  BuildContext context,
  String memberId, {
  TransferDraft draft = const TransferDraft(),
  TransferPreview? preview,
  VoidCallback? onCallGuardian,
}) async {
  final family = context.read<FamilyCubit>();
  if (family.state.isReady && family.state.data.member(memberId).isFrozen) {
    context.read<ShellCubit>().say('계좌가 동결되어 보낼 수 없어요. 보호자에게 해제를 요청하세요.');
    return;
  }
  await showFbSheet<void>(
    context,
    builder: (_) => TransferSheet(
      memberId: memberId,
      initialDraft: draft,
      initialPreview: preview,
      onCallGuardian: onCallGuardian,
    ),
  );
}

enum TransferStep { who, amount, check, question, waiting, done }

String maskDigits(String digits) {
  final d = digitsOnly(digits);
  return d.length < 8 ? d : '${d.substring(0, 3)}-••••-${d.substring(d.length - 4)}';
}

class TransferSheet extends StatefulWidget {
  final String memberId;
  final TransferDraft initialDraft;
  final TransferPreview? initialPreview;
  final VoidCallback? onCallGuardian;

  const TransferSheet({
    super.key,
    required this.memberId,
    this.initialDraft = const TransferDraft(),
    this.initialPreview,
    this.onCallGuardian,
  });

  @override
  State<TransferSheet> createState() => _TransferSheetState();
}

class _TransferSheetState extends State<TransferSheet> {
  late TransferStep _step;
  late TransferDraft _draft;
  late bool _newMode;
  TransferPreview? _preview;
  TransferResult? _result;
  ConfirmationQuestion? _question;
  String? _requestId;
  String? _error;
  String? _numberError;
  String? _nameError;
  bool _busy = false;

  final _number = TextEditingController();
  final _name = TextEditingController();
  final _amount = TextEditingController();
  final _numberFocus = FocusNode();
  final _nameFocus = FocusNode();
  final _amountFocus = FocusNode();
  final _warningFocus = FocusNode();
  String? _bank;

  @override
  void initState() {
    super.initState();
    _draft = widget.initialDraft;
    _preview = widget.initialPreview;
    _newMode = _draft.newAccount != null;
    _step = _preview != null ? TransferStep.check : TransferStep.who;
    final na = _draft.newAccount;
    if (na != null) {
      _bank = na.bank;
      _number.text = na.number;
      _name.text = na.name;
    }
    if (_draft.amount > 0) _amount.text = formatNumber(_draft.amount);
    if (_step == TransferStep.check && _preview != null && !_preview!.risk.isSafe) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _warningFocus.requestFocus();
      });
    }
  }

  @override
  void dispose() {
    _number.dispose();
    _name.dispose();
    _amount.dispose();
    _numberFocus.dispose();
    _nameFocus.dispose();
    _amountFocus.dispose();
    _warningFocus.dispose();
    super.dispose();
  }

  void _go(TransferStep step) => setState(() {
    _step = step;
    _error = null;
    _numberError = null;
    _nameError = null;
  });

  void _focusWarning() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _warningFocus.requestFocus();
    });
  }

  ShellCubit get _shell => context.read<ShellCubit>();
  FamilyCubit get _family => context.read<FamilyCubit>();

  // ---------------------------------------------------------------- 동작
  void _pickContact(Contact c) => setState(() {
    _draft = _draft.copyWith(contactId: c.id);
    _step = TransferStep.amount;
    _error = null;
  });

  void _submitNewAccount(List<String> banks) {
    final digits = digitsOnly(_number.text);
    final name = _name.text.trim();
    if (digits.length < 10 || digits.length > 14) {
      setState(() {
        _numberError = '계좌번호는 숫자 10~14자리로 입력해 주세요.';
        _nameError = null;
      });
      _numberFocus.requestFocus();
      return;
    }
    if (name.isEmpty) {
      setState(() {
        _numberError = null;
        _nameError = '받는 분 이름을 입력해 주세요.';
      });
      _nameFocus.requestFocus();
      return;
    }
    setState(() {
      _draft = TransferDraft(newAccount: NewAccount(bank: _bank ?? banks.first, number: digits, name: name), amount: _draft.amount);
      _step = TransferStep.amount;
      _error = null;
      _numberError = null;
      _nameError = null;
    });
  }

  void _addAmount(int add, int balance) {
    final now = int.tryParse(digitsOnly(_amount.text)) ?? 0;
    final next = add < 0 ? balance : (now + add).clamp(0, balance);
    _amount.text = formatNumber(next);
    if (_error != null) setState(() => _error = null);
  }

  Future<void> _check() async {
    final amount = int.tryParse(digitsOnly(_amount.text)) ?? 0;
    if (amount <= 0) {
      setState(() => _error = '1원 이상 금액을 입력해 주세요.');
      _amountFocus.requestFocus();
      return;
    }
    _draft = _draft.copyWith(amount: amount, confirmed: false, clearQuestionAnswer: true);
    setState(() => _busy = true);
    try {
      final preview = await _family.assessTransfer(widget.memberId, _draft);
      if (!mounted) return;
      setState(() {
        _preview = preview;
        _step = TransferStep.check;
        _busy = false;
        _error = null;
      });
      if (preview.risk.level == RiskLevel.high) {
        final next = preview.risk.needsApproval ? '보호자 확인이 필요해요.' : '보내기 전에 한 번 더 확인해 주세요.';
        _shell.say(
          '사기 위험이 높은 거래예요. ${preview.risk.easyExplanation} $next',
          toast: false,
          vibrate: const [120, 60, 120],
          alertSound: true,
        );
        _focusWarning();
      } else if (preview.risk.level == RiskLevel.caution) {
        _shell.say('한 번 더 확인이 필요해요. ${preview.risk.easyExplanation}', toast: false, vibrate: const [60]);
        _focusWarning();
      }
    } on ApiException catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = e.message;
        });
        _amountFocus.requestFocus();
      }
    }
  }

  Future<void> _answerQuestion(String option) async {
    _draft = _draft.copyWith(questionAnswer: option, confirmed: false);
    await _send(allowConfirm: false);
  }

  Future<void> _send({bool allowConfirm = true}) async {
    setState(() => _busy = true);
    try {
      final confirm = allowConfirm && _preview != null && !_preview!.risk.isSafe && !_preview!.needsQuestion;
      final draft = _draft.copyWith(confirmed: confirm);
      final result = await _family.submitTransfer(widget.memberId, draft);
      if (!mounted) return;
      if (result.needsQuestion) {
        setState(() {
          _busy = false;
          _draft = _draft.copyWith(confirmed: false, clearQuestionAnswer: true);
          _question = result.question;
          _step = TransferStep.question;
        });
        return;
      }
      if (result.isCaution && result.recipient != null && result.risk != null) {
        setState(() {
          _busy = false;
          _draft = _draft.copyWith(confirmed: false);
          _preview = TransferPreview(recipient: result.recipient!, amount: result.amount, risk: result.risk!);
          _step = TransferStep.check;
        });
        _shell.say('한 번 더 확인이 필요해요. ${result.risk!.easyExplanation}', toast: false, vibrate: const [60]);
        _focusWarning();
        return;
      }
      setState(() {
        _busy = false;
        _result = result;
        _requestId = result.request?.id;
        _step = result.isPending ? TransferStep.waiting : TransferStep.done;
      });
      if (result.isPending) {
        _shell.say('거래를 30분 동안 보류하고 보호자에게 알렸어요. ${result.request?.easyExplanation ?? ''}', toast: false, vibrate: const [60]);
        _focusWarning();
      } else {
        _shell.say('${won(result.amount)}을 보냈어요', toast: false);
      }
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      _shell.say(e.message, vibrate: const [80, 40, 80]);
    }
  }

  Future<void> _cancelHold(String requestId) async {
    setState(() => _busy = true);
    try {
      await _family.cancelRequest(requestId, widget.memberId);
      if (!mounted) return;
      setState(() => _busy = false);
      _shell.say('보류 중인 송금을 취소했어요');
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      _shell.say(e.message);
    }
  }

  Future<void> _reconfirmHold(String requestId, {required bool confirm}) async {
    setState(() => _busy = true);
    try {
      final r = await _family.reconfirmHold(requestId, widget.memberId, confirm: confirm);
      if (!mounted) return;
      setState(() => _busy = false);
      if (r.status == 'failed') {
        final reason = r.message.isNotEmpty ? r.message : (r.request?.failReason ?? '돈은 나가지 않았어요.');
        _shell.say('처리하지 못했어요 · $reason', vibrate: const [80, 40, 80]);
      } else {
        _shell.say(confirm ? '재확인 후 송금을 진행했어요' : '송금을 그만두었어요');
      }
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      _shell.say(e.message);
    }
  }

  void _close() => Navigator.of(context).maybePop();

  // ---------------------------------------------------------------- 화면
  @override
  Widget build(BuildContext context) {
    return BlocBuilder<FamilyCubit, FamilyState>(
      builder: (context, state) {
        if (!state.isReady) return const SizedBox(height: 120, child: Center(child: CircularProgressIndicator()));
        final data = state.data;
        final member = data.memberOrNull(widget.memberId);
        if (member == null) return const EmptyText('사용자를 찾을 수 없어요');
        final hidden = context.select((ShellCubit s) => s.state.prefs.hideBalance);
        return AnimatedSwitcher(
          duration: const Duration(milliseconds: 180),
          child: KeyedSubtree(
            key: ValueKey(_step),
            child: switch (_step) {
              TransferStep.who => _who(member, data, hidden),
              TransferStep.amount => _amountStep(member),
              TransferStep.check => _checkStep(data),
              TransferStep.question => _questionStep(),
              TransferStep.waiting => _waiting(member, data),
              TransferStep.done => _done(member, hidden),
            },
          ),
        );
      },
    );
  }

  Widget _who(Member m, FamilySnapshot data, bool hidden) {
    final c = context.fb;
    final banks = data.banks.isEmpty ? const ['핑거벨'] : data.banks;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SheetHead(title: '누구에게 보낼까요?', onClose: _close),
        Text('${m.account.name} · 잔액 ${wonOrHidden(m.balance, hidden: hidden)}', style: FbText.hint(c)),
        const SizedBox(height: 8),
        for (final contact in m.contacts)
          FbListRow(
            leading: TxLogo.initial(contact.name),
            title: Text.rich(
              TextSpan(
                children: [
                  TextSpan(text: contact.name),
                  TextSpan(text: '  ${contact.relation}', style: TextStyle(color: c.muted, fontWeight: FontWeight.w500)),
                ],
              ),
            ),
            subtitle: '${contact.bank} ${contact.number}',
            chevron: true,
            onTap: () => _pickContact(contact),
          ),
        if (!_newMode)
          FbListRow(
            leading: const TxLogo(icon: FbIcons.plus, blue: true),
            title: Text('새 계좌로 보내기', style: TextStyle(color: c.blue)),
            onTap: () => setState(() => _newMode = true),
          )
        else ...[
          const SizedBox(height: 10),
          DropdownButtonFormField<String>(
            initialValue: banks.contains(_bank) ? _bank : banks.first,
            items: [for (final b in banks) DropdownMenuItem(value: b, child: Text(b))],
            onChanged: (v) => _bank = v,
            decoration: const InputDecoration(labelText: '은행'),
          ),
          const SizedBox(height: 12.8),
          TextField(
            controller: _number,
            focusNode: _numberFocus,
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(14)],
            decoration: InputDecoration(
              hintText: '예: 33331200125678 (숫자 10~14자리)',
              labelText: '계좌번호',
              errorText: _numberError,
            ),
            onChanged: (_) {
              if (_numberError != null) setState(() => _numberError = null);
            },
          ),
          const SizedBox(height: 12.8),
          TextField(
            controller: _name,
            focusNode: _nameFocus,
            maxLength: 20,
            decoration: InputDecoration(
              hintText: '예: 김사랑',
              labelText: '받는 분 이름',
              counterText: '',
              errorText: _nameError,
            ),
            onChanged: (_) {
              if (_nameError != null) setState(() => _nameError = null);
            },
            onSubmitted: (_) => _submitNewAccount(banks),
          ),
          const SizedBox(height: 14),
          FbButton('다음', onPressed: () => _submitNewAccount(banks)),
        ],
      ],
    );
  }

  ({String name, String bank, String number, bool isNew}) _recipient(Member m) {
    final contact = _draft.contactId == null ? null : m.contact(_draft.contactId!);
    if (contact != null) return (name: contact.name, bank: contact.bank, number: contact.number, isNew: false);
    final na = _draft.newAccount;
    return (name: na?.name ?? '', bank: na?.bank ?? '', number: maskDigits(na?.number ?? ''), isNew: true);
  }

  Widget _amountStep(Member m) {
    final c = context.fb;
    final r = _recipient(m);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SheetHead(title: '얼마를 보낼까요?', onBack: () => _go(TransferStep.who), onClose: _close),
        Text.rich(
          TextSpan(
            children: [
              TextSpan(text: r.name, style: TextStyle(color: c.ink, fontWeight: FontWeight.w700)),
              TextSpan(text: '님 · ${r.bank} ${r.number}'),
              if (r.isNew) TextSpan(text: ' · 새 계좌', style: TextStyle(color: c.redStrong)),
            ],
          ),
          style: FbText.hint(c),
        ),
        const SizedBox(height: 19.2),
        Container(
          padding: const EdgeInsets.only(bottom: 8),
          decoration: BoxDecoration(border: Border(bottom: BorderSide(color: c.blue, width: 2))),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Expanded(
                child: TextField(
                  controller: _amount,
                  focusNode: _amountFocus,
                  autofocus: true,
                  keyboardType: TextInputType.number,
                  inputFormatters: const [ThousandsFormatter()],
                  style: FbText.balance(c),
                  onChanged: (_) {
                    if (_error != null) setState(() => _error = null);
                  },
                  onSubmitted: (_) => _check(),
                  decoration: InputDecoration(
                    labelText: '보낼 금액 (원)',
                    hintText: '예: 50,000',
                    hintStyle: FbText.balance(c).copyWith(color: c.faint),
                    filled: false,
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    contentPadding: EdgeInsets.zero,
                    isDense: true,
                  ),
                ),
              ),
              Text('원', style: TextStyle(fontSize: 22.4, fontWeight: FontWeight.w700, color: c.ink)),
            ],
          ),
        ),
        const SizedBox(height: 14.4),
        Row(
          children: [
            for (final (v, label) in const [(10000, '+1만'), (50000, '+5만'), (100000, '+10만'), (-1, '전액')]) ...[
              if (v != 10000) const SizedBox(width: 6),
              Expanded(
                child: Material(
                  color: c.soft,
                  borderRadius: BorderRadius.circular(10),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: () => _addAmount(v, m.balance),
                    child: Container(
                      constraints: const BoxConstraints(minHeight: 57),
                      alignment: Alignment.center,
                      padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 4),
                      child: Text(
                        label,
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 13.6, fontWeight: FontWeight.w700, color: c.ink2),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
        const SizedBox(height: 10),
        Text('보낼 수 있는 금액 ${won(m.balance)}', style: FbText.hint(c)),
        _ErrorText(_error),
        FbButton('다음', busy: _busy, onPressed: _check),
      ],
    );
  }

  Widget _checkStep(FamilySnapshot data) {
    final c = context.fb;
    final p = _preview!;
    final risk = p.risk;
    final safe = risk.isSafe;
    final model = risk.model;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SheetHead(onBack: () => _go(TransferStep.amount), onClose: _close),
        Row(
          children: [
            Icon(FbIcons.sparkle, size: 15, color: c.blue),
            const SizedBox(width: 4.8),
            Text('AI 안심 점검', style: TextStyle(fontSize: 12.8, fontWeight: FontWeight.w700, color: c.blue)),
          ],
        ),
        const SizedBox(height: 6.4),
        Focus(
          focusNode: _warningFocus,
          child: Semantics(
            liveRegion: true,
            header: true,
            child: Row(
              children: [
                ExcludeSemantics(
                  child: Icon(
                    safe ? FbIcons.check : FbIcons.alert,
                    size: 22,
                    color: safe ? c.blueStrong : c.redStrong,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    risk.level.title,
                    style: TextStyle(
                      fontSize: 21.6,
                      fontWeight: FontWeight.w800,
                      letterSpacing: -.8,
                      color: safe ? c.ink : c.redStrong,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        RiskLevelMeter(level: risk.level.index),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(child: Text('위험도', style: TextStyle(fontSize: 13.1, fontWeight: FontWeight.w600, color: c.muted))),
            Text.rich(
              TextSpan(
                children: [
                  TextSpan(text: '${risk.score}점', style: TextStyle(fontWeight: FontWeight.w800, color: safe ? c.ink : c.redStrong)),
                  const TextSpan(text: ' / 100'),
                ],
              ),
              style: TextStyle(fontSize: 13.1, fontWeight: FontWeight.w600, color: c.muted),
            ),
          ],
        ),
        const SizedBox(height: 7.2),
        FbRail(fraction: risk.score / 100, color: safe ? c.blue : c.red, height: 7.2),
        const SizedBox(height: 16),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14.4),
          decoration: BoxDecoration(color: c.soft, borderRadius: BorderRadius.circular(14)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(risk.easyExplanation, style: TextStyle(fontSize: 13.8, height: 1.75, color: c.ink2, fontWeight: FontWeight.w600)),
              if (risk.signals.length > 1) ...[
                const SizedBox(height: 6),
                for (final s in risk.signals) BulletText(s.label, style: TextStyle(fontSize: 13.4, height: 1.7, color: c.ink2)),
              ],
            ],
          ),
        ),
        if (model != null) ...[
          const SizedBox(height: 8),
          Text(
            'Isolation Forest 모델 · 최근 거래 ${model.trainedOn}건으로 학습${model.anomaly ? ' · 이상 패턴 감지' : ''}',
            style: FbText.small(c),
          ),
        ],
        if (risk.level == RiskLevel.caution && !risk.needsApproval) ...[
          const SizedBox(height: 12.8),
          Text(
            '받는 분과 금액을 다시 확인한 뒤 맞으면 진행해 주세요.',
            style: TextStyle(fontSize: 13.4, height: 1.6, color: c.redStrong, fontWeight: FontWeight.w600),
          ),
        ],
        if (risk.level == RiskLevel.high) ...[
          const SizedBox(height: 12.8),
          Text(
            risk.needsApproval
                ? '전화로 송금을 재촉받고 있다면 지금 전화를 끊고 보호자에게 먼저 연락하세요.'
                : '전화로 송금을 재촉받고 있다면 지금 전화를 끊고 받는 분을 직접 확인하세요.',
            style: TextStyle(fontSize: 13.4, height: 1.6, color: c.redStrong, fontWeight: FontWeight.w600),
          ),
        ],
        const SizedBox(height: 16),
        _SummaryLine('받는 분', '${p.recipient.name} · ${p.recipient.bank}'),
        const SizedBox(height: 9.6),
        _SummaryLine('보낼 금액', won(p.amount)),
        if (risk.needsApproval) ...[
          const SizedBox(height: 12),
          Text('거래가 30분 동안 보류되고 보호자 ${data.guardian.name}님께 알림이 가요.', style: FbText.hint(c)),
        ],
        const SizedBox(height: 22.4),
        FbButtonRow(
          flex: const [10, 18],
          children: [
            FbButton.gray('취소', onPressed: _close),
            FbButton(
              risk.needsApproval
                  ? '보호자에게 확인 요청'
                  : safe
                  ? '보내기'
                  : '확인했어요, 보내기',
              busy: _busy,
              onPressed: _send,
            ),
          ],
        ),
        if (!safe) ...[
          const SizedBox(height: 10),
          FraudHelpButton(
            onCallGuardian: widget.onCallGuardian,
            guardianName: data.guardian.name,
          ),
        ],
      ],
    );
  }

  Widget _questionStep() {
    final q = _question!;
    return ConfirmationQuestionView(
      question: q.question,
      options: q.options,
      busy: _busy,
      onBack: () => _go(TransferStep.check),
      onClose: _close,
      onAskGuardian: widget.onCallGuardian,
      onSelected: _answerQuestion,
    );
  }

  Widget _waiting(Member member, FamilySnapshot data) {
    final c = context.fb;
    final req = _requestId == null ? null : data.request(_requestId!);
    if (req != null && !req.isActive) {
      final ok = req.status == 'approved';
      final (title, body) = switch (req.status) {
        'approved' => ('송금을 마쳤어요', '보류가 해제되어 정상적으로 보냈어요.'),
        'rejected' => ('보호자가 거절했어요', '돈은 나가지 않았어요.'),
        'expired' => ('재확인 시간이 지나 취소했어요', '24시간 동안 재확인이 없어 돈은 나가지 않았어요.'),
        'cancelled' => ('송금이 취소됐어요', '보류 중인 요청을 취소해 돈은 나가지 않았어요.'),
        _ => ('처리하지 못했어요', req.failReason ?? '돈은 나가지 않았어요.'),
      };
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SheetHead(onClose: _close),
          CenterBlock(
            icon: ResultIcon(ok ? FbIcons.check : FbIcons.close, tone: ok ? ResultTone.blue : ResultTone.red),
            title: title,
            body: '${req.title} · ${won(req.amount)}\n$body',
          ),
          const SizedBox(height: 22.4),
          FbButton('확인', onPressed: _close),
        ],
      );
    }
    if (req != null && req.isReconfirm && !member.isChild) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SheetHead(onClose: _close),
          CenterBlock(
            icon: const ResultIcon(FbIcons.alert, tone: ResultTone.red),
            title: '본인 재확인 대기',
            body: '${req.title} · ${won(req.amount)}\n${req.easyExplanation}\n보호자 응답 없이 보류 시간이 지났어요. 다시 한 번 확인해 주세요.',
          ),
          const SizedBox(height: 22.4),
          FbButtonRow(
            children: [
              FbButton.gray('그만두기', busy: _busy, onPressed: () => _reconfirmHold(req.id, confirm: false)),
              FbButton.gray('그래도 진행', busy: _busy, onPressed: () => _reconfirmHold(req.id, confirm: true)),
            ],
          ),
          const SizedBox(height: 8),
          FbButton.gray(
            '보호자에게 전화',
            icon: FbIcons.phone,
            onPressed: widget.onCallGuardian ?? () => _shell.say('(시연) 보호자 ${data.guardian.name}님께 전화를 연결해요'),
          ),
          const SizedBox(height: 8),
          FraudHelpButton(onCallGuardian: widget.onCallGuardian, guardianName: data.guardian.name),
        ],
      );
    }
    // Figma "30분 동안 해지를 보류했어요"와 같은 구성: 원형 카운트다운, 보호자 알림, [송금 취소하기(되돌리기)], [보호자와 통화하기].
    final expires = req?.expiresAt;
    final total = expires == null ? Duration.zero : expires.difference(req!.createdAt);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SheetHead(onClose: _close),
        Row(
          children: [
            ExcludeSemantics(child: Icon(Icons.verified_user_outlined, size: 16, color: c.blue)),
            const SizedBox(width: 6),
            Flexible(
              child: Text('핑거벨 · 송금 보호', style: TextStyle(fontSize: 13.2, fontWeight: FontWeight.w700, color: c.blueStrong)),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Focus(
          focusNode: _warningFocus,
          child: Semantics(
            liveRegion: true,
            header: true,
            child: Text(
              '30분 동안 송금을 보류했어요',
              style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800, letterSpacing: -.6, height: 1.35, color: c.ink),
            ),
          ),
        ),
        if (expires != null) ...[
          const SizedBox(height: 20),
          CountdownRing(
            until: expires,
            now: context.read<FamilyCubit>().now,
            total: total > Duration.zero ? total : const Duration(minutes: 30),
            caption: '송금 보류 중',
          ),
        ],
        const SizedBox(height: 20),
        Text(
          '보호자에게 알렸어요.\n확인하면 바로 알려드려요',
          style: FbText.body(c).copyWith(fontWeight: FontWeight.w700, color: c.ink),
        ),
        if ((req?.easyExplanation ?? '').isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(req!.easyExplanation, style: FbText.small(c).copyWith(color: c.ink2)),
        ],
        const SizedBox(height: 20),
        if (req != null) ...[
          FbButton('송금 취소하기(되돌리기)', busy: _busy, onPressed: () => _cancelHold(req.id)),
          const SizedBox(height: 8),
        ],
        FbButton(
          '보호자와 통화하기',
          variant: FbButtonVariant.white,
          onPressed: widget.onCallGuardian ?? () => _shell.say('(시연) 보호자 ${data.guardian.name}님께 전화를 연결해요'),
        ),
        const SizedBox(height: 8),
        FbButton.gray('보호자 화면에서 확인하기 (시연)', onPressed: () => _shell.goto(Persona.guardian, AppTab.home)),
        const SizedBox(height: 8),
        FraudHelpButton(onCallGuardian: widget.onCallGuardian, guardianName: data.guardian.name),
        const SizedBox(height: 8),
        FbButton.gray('닫기', onPressed: _close),
      ],
    );
  }

  Widget _done(Member m, bool hidden) {
    final r = _result!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SheetHead(onClose: _close),
        CenterBlock(
          icon: const ResultIcon(FbIcons.check),
          title: '${r.recipient?.name ?? ''}님께 ${won(r.amount)}을 보냈어요',
          body: '남은 잔액 ${wonOrHidden(m.balance, hidden: hidden)}',
        ),
        const SizedBox(height: 22.4),
        FbButton('확인', onPressed: _close),
      ],
    );
  }
}

class _ErrorText extends StatelessWidget {
  final String? text;
  const _ErrorText(this.text);

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(2, 8, 2, 11),
    child: Semantics(
      liveRegion: true,
      child: Text(
        text ?? '',
        style: TextStyle(fontSize: 12.8, fontWeight: FontWeight.w600, color: context.fb.redStrong),
      ),
    ),
  );
}

class _SummaryLine extends StatelessWidget {
  final String label;
  final String value;
  const _SummaryLine(this.label, this.value);

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: TextStyle(fontSize: 14.4, color: c.muted)),
        const SizedBox(width: 16),
        Expanded(
          child: Text(
            value,
            textAlign: TextAlign.right,
            style: TextStyle(fontSize: 14.4, fontWeight: FontWeight.w700, color: c.ink),
          ),
        ),
      ],
    );
  }
}
