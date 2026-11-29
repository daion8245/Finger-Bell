import 'package:flutter/material.dart';

import '../theme/fb_colors.dart';
import '../theme/fb_icons.dart';
import '../theme/fb_text.dart';
import '../theme/fb_theme.dart';

/// 흰 카드 (Figma: radius 16, 옅은 테두리). 고대비 모드에서는 진한 테두리를 두릅니다.
/// [borderColor]로 주의(노랑)·위험(빨강) 카드의 테두리 색을 바꿉니다.
class FbCard extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry padding;
  final Color? color;
  final Color? borderColor;

  const FbCard({super.key, required this.child, this.padding = const EdgeInsets.all(20), this.color, this.borderColor});

  /// 목록 카드: 위아래 여백만 줄인 카드.
  const FbCard.list({super.key, required this.child, this.color, this.borderColor})
    : padding = const EdgeInsets.symmetric(horizontal: 20, vertical: 8);

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    return Container(
      decoration: BoxDecoration(
        color: color ?? c.card,
        borderRadius: BorderRadius.circular(16),
        border: c.cardBorder != null
            ? Border.all(color: c.cardBorder!, width: 2)
            : Border.all(color: borderColor ?? c.line),
      ),
      padding: padding,
      child: child,
    );
  }
}

/// 왼쪽에 남보라 띠가 있는 알림 카드 (Figma 주의 모드 카드·보호자 위험 알림).
class FbAccentCard extends StatelessWidget {
  final Widget child;
  final Color color;
  final Color? accent;
  final EdgeInsetsGeometry padding;

  const FbAccentCard({super.key, required this.child, required this.color, this.accent, this.padding = const EdgeInsets.all(18)});

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    // 둥근 모서리에는 보이는 테두리 색이 하나여야 하므로, 고대비에서는 네 변 모두 진한 테두리 색입니다.
    final hc = c.cardBorder;
    final side = hc == null ? BorderSide.none : BorderSide(color: hc, width: 2);
    return Container(
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(16),
        border: Border(left: BorderSide(color: hc ?? accent ?? c.blue, width: 4), top: side, right: side, bottom: side),
      ),
      padding: padding,
      child: child,
    );
  }
}

/// 카드 밖 화면 소제목 (Figma "최근 거래", "최근 거래내역 >"). [onTap]이 있으면 오른쪽 화살표와 함께 누를 수 있습니다.
class SectionTitle extends StatelessWidget {
  final String title;
  final String? trailing;
  final VoidCallback? onTap;

  const SectionTitle(this.title, {super.key, this.trailing, this.onTap});

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    final row = ConstrainedBox(
      constraints: BoxConstraints(minHeight: onTap != null ? 57 : 40),
      child: Row(
        children: [
          Flexible(child: Semantics(header: true, child: Text(title, style: FbText.cardTitle(c).copyWith(fontSize: 20)))),
          if (onTap != null) ExcludeSemantics(child: Icon(FbIcons.chevron, size: 24, color: c.ink)),
          const Spacer(),
          if (trailing != null) Text(trailing!, style: FbText.note(c)),
        ],
      ),
    );
    if (onTap == null) return row;
    return Semantics(button: true, child: InkWell(onTap: onTap, borderRadius: BorderRadius.circular(12), child: row));
  }
}

/// 카드 안의 제목 + 설명.
class CardTitle extends StatelessWidget {
  final String title;
  final String? desc;

  const CardTitle(this.title, {super.key, this.desc});

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Semantics(header: true, child: Text(title, style: FbText.cardTitle(c))),
        const SizedBox(height: 5.6),
        if (desc != null) ...[Text(desc!, style: FbText.cardDesc(c)), const SizedBox(height: 12)],
      ],
    );
  }
}

/// 목록 카드 머리: 제목 + [전체보기]
class ListHead extends StatelessWidget {
  final String title;
  final String? action;
  final VoidCallback? onAction;

  const ListHead(this.title, {super.key, this.action, this.onAction});

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    return Row(
      children: [
        Expanded(child: Semantics(header: true, child: Text(title, style: FbText.cardTitle(c)))),
        if (action != null)
          TextButton(
            onPressed: onAction,
            style: TextButton.styleFrom(
              foregroundColor: c.muted,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
              minimumSize: const Size(57, 57),
              textStyle: const TextStyle(fontFamily: FbTheme.fontFamily, fontSize: 13.1, fontWeight: FontWeight.w700),
            ),
            child: Text(action!),
          ),
      ],
    );
  }
}

/// 화면 머리말 (.greet / .page-title).
class Greeting extends StatelessWidget {
  final String title;
  final String? sub;

  const Greeting(this.title, {super.key, this.sub});

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    return Padding(
      padding: const EdgeInsets.fromLTRB(2.4, 11, 2.4, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (sub != null) ...[Text(sub!, style: FbText.greetSub(c)), const SizedBox(height: 4.8)],
          Semantics(header: true, child: Text(title, style: FbText.greet(c))),
        ],
      ),
    );
  }
}
