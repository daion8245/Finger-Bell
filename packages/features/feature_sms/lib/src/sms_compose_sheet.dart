import 'package:core_ui/core_ui.dart';
import 'package:flutter/material.dart';

typedef SmsSendCallback = Future<void> Function({
  required String recipientId,
  required String senderPhone,
  required String senderName,
  required String body,
});

typedef SmsRecipientOption = (String id, String label);

const List<SmsRecipientOption> defaultSmsRecipients = [
  ('senior', '어르신 (김순자)'),
  ('child', '아이 (이민준)'),
];

/// 일반 문자 앱에서 새 문자를 직접 작성해 보내는 시트.
Future<void> openSmsComposeSheet(
  BuildContext context, {
  required SmsSendCallback onSendSms,
  List<SmsRecipientOption> recipients = defaultSmsRecipients,
  String initialSenderPhone = '02-0000-1332',
  String initialSenderName = '',
}) => showFbSheet<void>(
  context,
  builder: (_) => SmsComposeSheet(
    onSendSms: onSendSms,
    recipients: recipients,
    initialSenderPhone: initialSenderPhone,
    initialSenderName: initialSenderName,
  ),
);

class SmsComposeSheet extends StatefulWidget {
  final SmsSendCallback onSendSms;
  final List<SmsRecipientOption> recipients;
  final String initialSenderPhone;
  final String initialSenderName;

  const SmsComposeSheet({
    super.key,
    required this.onSendSms,
    this.recipients = defaultSmsRecipients,
    this.initialSenderPhone = '02-0000-1332',
    this.initialSenderName = '',
  });

  @override
  State<SmsComposeSheet> createState() => _SmsComposeSheetState();
}

class _SmsComposeSheetState extends State<SmsComposeSheet> {
  late final TextEditingController _phoneController;
  late final TextEditingController _nameController;
  final _bodyController = TextEditingController();
  late String _recipientId;
  bool _sending = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _phoneController = TextEditingController(text: widget.initialSenderPhone);
    _nameController = TextEditingController(text: widget.initialSenderName);
    final options = widget.recipients.isNotEmpty ? widget.recipients : defaultSmsRecipients;
    _recipientId = options.first.$1;
  }

  @override
  void dispose() {
    _phoneController.dispose();
    _nameController.dispose();
    _bodyController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final body = _bodyController.text.trim();
    final phone = _phoneController.text.trim();
    if (phone.isEmpty) {
      setState(() => _error = '보내는 번호를 입력해 주세요');
      return;
    }
    if (body.isEmpty) {
      setState(() => _error = '보낼 문자 내용을 입력해 주세요');
      return;
    }
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      await widget.onSendSms(
        recipientId: _recipientId,
        senderPhone: phone,
        senderName: _nameController.text.trim(),
        body: body,
      );
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _sending = false;
        _error = '$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        const SheetHead(title: '새 메시지'),
        Text('받는 사람', style: FbText.small(c)),
        const SizedBox(height: 6),
        FbSegmented<String>(
          options: widget.recipients.isNotEmpty ? widget.recipients : defaultSmsRecipients,
          value: _recipientId,
          onChanged: (v) => setState(() => _recipientId = v),
        ),
        const SizedBox(height: 12),
        Text('보내는 번호', style: FbText.small(c)),
        const SizedBox(height: 6),
        TextField(
          key: const ValueKey('sms-compose-phone'),
          controller: _phoneController,
          decoration: const InputDecoration(
            hintText: '예: 02-0000-1332',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        Text('보내는 사람 이름 (선택)', style: FbText.small(c)),
        const SizedBox(height: 6),
        TextField(
          key: const ValueKey('sms-compose-name'),
          controller: _nameController,
          decoration: const InputDecoration(
            hintText: '예: 김민수 또는 택배',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        Text('문자 내용', style: FbText.small(c)),
        const SizedBox(height: 6),
        TextField(
          key: const ValueKey('sms-compose-body'),
          controller: _bodyController,
          maxLines: 4,
          minLines: 3,
          decoration: const InputDecoration(
            hintText: '보낼 문자 내용을 입력하세요',
            border: OutlineInputBorder(),
          ),
        ),
        if (_error != null) ...[
          const SizedBox(height: 8),
          Text(_error!, style: TextStyle(color: c.redStrong, fontWeight: FontWeight.w700)),
        ],
        const SizedBox(height: 16),
        FbButton(
          '보내기',
          key: const ValueKey('sms-compose-send'),
          busy: _sending,
          onPressed: _sending ? null : _submit,
        ),
      ],
    );
  }
}
