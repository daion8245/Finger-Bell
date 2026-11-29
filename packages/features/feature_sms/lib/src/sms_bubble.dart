import 'package:core_family/core_family.dart';
import 'package:core_ui/core_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import 'sms_format.dart';

/// 받은 문자 말풍선 (Figma 1단계): 링크는 분홍 바탕으로 눈에 띄게, 링크·번호는 57dp 이상 미리보기 줄로 붙입니다.
/// 위험·주의 문자는 그 아래 "왜 위험할까요?" 카드, [이 문자 지우기], 링크는 열지 않을게요, [사기 신고·도움]을 붙입니다
/// (기획서 5.2, 7.3).
class SmsBubble extends StatefulWidget {
  final SmsMessage message;
  final DateTime? now;
  final bool showRiskWarnings;
  final ValueChanged<String> onTapLink;
  final ValueChanged<String>? onTapPhone;
  final VoidCallback? onCallGuardian;
  final VoidCallback? onDelete;
  final VoidCallback? onKeepLinkClosed;

  const SmsBubble({
    super.key,
    required this.message,
    this.now,
    this.showRiskWarnings = true,
    required this.onTapLink,
    this.onTapPhone,
    this.onCallGuardian,
    this.onDelete,
    this.onKeepLinkClosed,
  });

  @override
  State<SmsBubble> createState() => _SmsBubbleState();
}

class _SmsBubbleState extends State<SmsBubble> {
  final List<TapGestureRecognizer> _recognizers = [];
  late List<SmsBodySegment> _segments;

  @override
  void initState() {
    super.initState();
    _rebuildSegments();
  }

  @override
  void didUpdateWidget(SmsBubble oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.message.body != widget.message.body ||
        oldWidget.message.links != widget.message.links ||
        oldWidget.message.phones != widget.message.phones ||
        (oldWidget.onTapPhone == null) != (widget.onTapPhone == null)) {
      _rebuildSegments();
    }
  }

  void _disposeRecognizers() {
    for (final r in _recognizers) {
      r.dispose();
    }
    _recognizers.clear();
  }

  void _rebuildSegments() {
    _disposeRecognizers();
    _segments = parseSmsBodySegments(
      widget.message.body,
      links: widget.message.links,
      phones: widget.message.phones,
    );
  }

  @override
  void dispose() {
    _disposeRecognizers();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.fb;

    _disposeRecognizers();
    const baseStyle = TextStyle(fontSize: 16, height: 1.5, fontWeight: FontWeight.w500);
    final normalStyle = baseStyle.copyWith(color: c.ink);
    final phoneStyle = baseStyle.copyWith(
      color: c.blue,
      fontWeight: FontWeight.w700,
      decoration: TextDecoration.underline,
      decorationColor: c.blue,
    );
    // Figma: 문자 속 링크는 분홍 바탕에 밑줄로 보여 줍니다.
    final linkStyle = phoneStyle.copyWith(backgroundColor: c.redSoft);

    final spans = <InlineSpan>[];
    final previewLinks = <String>[];
    final previewPhones = <String>[];

    for (final seg in _segments) {
      if (seg.kind == SmsSegmentKind.link) {
        final tap = TapGestureRecognizer()..onTap = () => widget.onTapLink(seg.text);
        _recognizers.add(tap);
        spans.add(
          TextSpan(
            text: seg.text,
            style: linkStyle,
            recognizer: tap,
            semanticsLabel: '문자 속 인터넷 주소 ${seg.text}',
          ),
        );
        if (!previewLinks.contains(seg.text)) {
          previewLinks.add(seg.text);
        }
      } else if (seg.kind == SmsSegmentKind.phone && widget.onTapPhone != null) {
        final tap = TapGestureRecognizer()..onTap = () => widget.onTapPhone!(seg.text);
        _recognizers.add(tap);
        spans.add(
          TextSpan(
            text: seg.text,
            style: phoneStyle,
            recognizer: tap,
            semanticsLabel: '${seg.text} 번호로 통화',
          ),
        );
        if (!previewPhones.contains(seg.text)) {
          previewPhones.add(seg.text);
        }
      } else {
        spans.add(TextSpan(text: seg.text, style: normalStyle));
      }
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final bubble = Container(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          decoration: BoxDecoration(
            color: c.line,
            borderRadius: const BorderRadius.only(
              topLeft: Radius.circular(4),
              topRight: Radius.circular(16),
              bottomLeft: Radius.circular(16),
              bottomRight: Radius.circular(16),
            ),
            border: c.cardBorder != null ? Border.all(color: c.cardBorder!, width: 1.5) : null,
          ),
          child: Text.rich(
            TextSpan(children: spans),
            key: ValueKey('sms-bubble-text-${widget.message.id}'),
            softWrap: true,
          ),
        );

        final hasPreviews = previewLinks.isNotEmpty || previewPhones.isNotEmpty;
        final showWarning = widget.showRiskWarnings && widget.message.hasWarning;
        if (!hasPreviews && !showWarning) {
          return bubble;
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            bubble,
            for (final url in previewLinks) ...[
              const SizedBox(height: 8),
              _SmsActionPreviewRow(
                key: ValueKey('sms-link-preview-$url'),
                icon: Icons.link_rounded,
                title: extractSmsLinkHost(url),
                subtitle: '링크',
                semanticLabel: '문자 속 인터넷 주소 $url',
                onTap: () => widget.onTapLink(url),
              ),
            ],
            for (final phone in previewPhones) ...[
              const SizedBox(height: 8),
              _SmsActionPreviewRow(
                key: ValueKey('sms-phone-preview-$phone'),
                icon: Icons.phone_outlined,
                title: phone,
                subtitle: '전화 걸기',
                semanticLabel: '$phone 번호로 통화',
                onTap: () => widget.onTapPhone!(phone),
              ),
            ],
            if (showWarning) ...[
              const SizedBox(height: 12),
              _SmsWarningCard(
                message: widget.message,
                onCallGuardian: widget.onCallGuardian,
                onDelete: widget.onDelete,
                onKeepLinkClosed: previewLinks.isEmpty ? null : widget.onKeepLinkClosed,
              ),
            ],
          ],
        );
      },
    );
  }
}

class _SmsActionPreviewRow extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final String semanticLabel;
  final VoidCallback onTap;

  const _SmsActionPreviewRow({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.semanticLabel,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    return Semantics(
      button: true,
      label: semanticLabel,
      onTap: onTap,
      excludeSemantics: true,
      child: Material(
        color: c.card,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: c.cardBorder ?? c.line, width: c.cardBorder != null ? 1.5 : 1),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          child: ConstrainedBox(
            // 58dp ensures the rounded physical height stays >= 57dp at 2.625x density.
            constraints: const BoxConstraints(minHeight: 58),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Row(
                children: [
                  Icon(icon, size: 20, color: c.blue),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 15.5,
                            fontWeight: FontWeight.w800,
                            color: c.blue,
                            decoration: TextDecoration.underline,
                            decorationColor: c.blue,
                          ),
                        ),
                        Text(subtitle, style: FbText.small(c)),
                      ],
                    ),
                  ),
                  Icon(Icons.chevron_right_rounded, size: 18, color: c.muted),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

const _circled = ['①', '②', '③', '④', '⑤', '⑥', '⑦', '⑧', '⑨'];

/// Figma 1단계 "왜 위험할까요?": 번호 붙인 이유, [이 문자 지우기], 링크는 열지 않을게요, [사기 신고·도움].
class _SmsWarningCard extends StatelessWidget {
  final SmsMessage message;
  final VoidCallback? onCallGuardian;
  final VoidCallback? onDelete;
  final VoidCallback? onKeepLinkClosed;

  const _SmsWarningCard({required this.message, this.onCallGuardian, this.onDelete, this.onKeepLinkClosed});

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    final danger = message.isDanger;
    final fg = danger ? c.redStrong : c.warningStrong;
    return Semantics(
      container: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          FbCard(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Semantics(label: danger ? '위험 경고' : '주의', child: Icon(Icons.warning_amber_rounded, size: 20, color: fg)),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        danger ? '사기 의심 문자' : '주의가 필요한 문자',
                        style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800, color: fg),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text('왜 위험할까요?', style: TextStyle(fontSize: 19, fontWeight: FontWeight.w800, color: c.ink)),
                const SizedBox(height: 8),
                for (var i = 0; i < message.reasons.length; i++)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(
                      '${_circled[i % _circled.length]} ${message.reasons[i]}',
                      style: TextStyle(fontSize: 14.5, height: 1.5, color: c.ink2),
                    ),
                  ),
                if (message.explanation.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Text(
                    message.explanation,
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, height: 1.45, color: c.ink),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 12),
          if (onDelete != null) ...[
            FbButton('이 문자 지우기', variant: FbButtonVariant.red, onPressed: onDelete),
            const SizedBox(height: 4),
          ],
          if (onKeepLinkClosed != null)
            FbTextButton('링크는 열지 않을게요', color: c.blue, fontSize: 15.5, onPressed: onKeepLinkClosed),
          const SizedBox(height: 4),
          FraudHelpButton(onCallGuardian: onCallGuardian),
        ],
      ),
    );
  }
}
