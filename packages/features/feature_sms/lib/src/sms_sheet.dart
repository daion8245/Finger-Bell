import 'package:core_family/core_family.dart';
import 'package:core_shell/core_shell.dart';
import 'package:core_ui/core_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import 'sms_bubble.dart';
import 'sms_compose_sheet.dart';
import 'sms_format.dart';

/// 휴대폰 문자 화면 시트를 엽니다 (기획서 5.2).
/// [initialSenderPhone]을 주면 해당 발신 번호의 대화를 바로 보여 줍니다.
Future<void> openSmsSheet(
  BuildContext context,
  String memberId, {
  String? initialSenderPhone,
  ValueChanged<String>? onTapPhone,
  VoidCallback? onCallGuardian,
}) => showFbSheet<void>(
  context,
  builder: (_) => SmsSheet(
    memberId: memberId,
    initialSenderPhone: initialSenderPhone,
    onTapPhone: onTapPhone,
    onCallGuardian: onCallGuardian,
  ),
);

/// 시연용 문자 화면 (Figma 1단계): 문자 목록 · 대화 · 링크 차단 화면.
/// 번호를 누르면 "앱 내 인터넷 통화로 연결할까요?"를 먼저 묻습니다 (Figma 2단계).
class SmsSheet extends StatefulWidget {
  final String memberId;
  final String? initialSenderPhone;
  final int selectionTick;
  final bool asScreen;
  final bool showRiskWarnings;
  final ValueChanged<String>? onTapPhone;
  final VoidCallback? onCallGuardian;
  final SmsSendCallback? onSendSms;
  final List<SmsRecipientOption>? composeRecipients;
  final String? composeDefaultPhone;
  final String? composeDefaultName;

  const SmsSheet({
    super.key,
    required this.memberId,
    this.initialSenderPhone,
    this.selectionTick = 0,
    this.asScreen = false,
    this.showRiskWarnings = true,
    this.onTapPhone,
    this.onCallGuardian,
    this.onSendSms,
    this.composeRecipients,
    this.composeDefaultPhone,
    this.composeDefaultName,
  });

  @override
  State<SmsSheet> createState() => _SmsSheetState();
}

class _SmsSheetState extends State<SmsSheet> {
  String? _selectedPhone;
  ({SmsMessage message, String url})? _blocked;

  // shortcut: [이 문자 지우기]는 서버에 지우기 API가 없어 이 화면에서만 숨깁니다. 앱을 다시 켜면 다시 보여요.
  // 시연 뒤에도 지워진 채로 남아야 하면 서버에 지우기 API를 추가하세요.
  final Set<String> _hidden = {};

  @override
  void initState() {
    super.initState();
    _selectedPhone = widget.initialSenderPhone;
  }

  @override
  void didUpdateWidget(SmsSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.memberId != oldWidget.memberId ||
        widget.initialSenderPhone != oldWidget.initialSenderPhone ||
        widget.selectionTick != oldWidget.selectionTick) {
      _selectedPhone = widget.initialSenderPhone;
      _blocked = null;
    }
  }

  void _say(String message, {bool speak = false}) {
    try {
      context.read<ShellCubit>().say(message, toast: !speak, vibrate: const [], speak: speak);
    } catch (_) {}
  }

  void _openConversation(String senderPhone) {
    setState(() {
      _selectedPhone = senderPhone;
      _blocked = null;
    });
  }

  void _closeConversation() {
    setState(() {
      _selectedPhone = null;
      _blocked = null;
    });
  }

  void _openBlockedLink(SmsMessage message, String url) {
    setState(() => _blocked = (message: message, url: url));
    _say('이 링크를 열지 않았어요. ${message.explanation}', speak: true);
  }

  void _closeBlockedLink() => setState(() => _blocked = null);

  void _deleteMessage(SmsMessage message) {
    setState(() {
      _hidden.add(message.id);
      _selectedPhone = null;
      _blocked = null;
    });
    _say('문자를 지웠어요');
  }

  /// Figma 2단계: 번호를 누르면 시연용 인터넷 통화로 연결할지 먼저 묻습니다.
  Future<void> _confirmCall(String phone) async {
    final ok = await showFbSheet<bool>(
      context,
      builder: (ctx) {
        final c = ctx.fb;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const SizedBox(height: 8),
            Semantics(
              header: true,
              child: Text(
                '앱 내 인터넷 통화로\n연결할까요?',
                style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800, height: 1.35, letterSpacing: -.5, color: c.ink),
              ),
            ),
            const SizedBox(height: 10),
            Text('실제 전화가 아닌 시연용 통화예요.\n앱 안에서 인터넷으로 연결해요.', style: FbText.body(c)),
            const SizedBox(height: 20),
            FbButton('통화하기', onPressed: () => Navigator.of(ctx).pop(true)),
            const SizedBox(height: 8),
            FbButton.gray('취소', onPressed: () => Navigator.of(ctx).pop(false)),
          ],
        );
      },
    );
    if (ok == true && mounted) widget.onTapPhone?.call(phone);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    return BlocBuilder<FamilyCubit, FamilyState>(
      builder: (context, state) {
        if (!state.isReady) {
          return const SizedBox(height: 120, child: Center(child: CircularProgressIndicator()));
        }
        final member = state.data.memberOrNull(widget.memberId);
        if (member == null) {
          return Center(child: Text('받은 문자가 없어요', style: FbText.body(c)));
        }

        final now = context.read<FamilyCubit>().now();
        final conversations = [
          for (final conv in sortSmsConversationsNewestFirst(member.smsConversations))
            if (_visible(conv).isNotEmpty) conv,
        ];
        final active = _selectedPhone == null
            ? null
            : conversations.where((c) => c.senderPhone == _selectedPhone).firstOrNull;
        final blocked = _blocked;
        final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
        final onTapPhone = widget.onTapPhone == null ? null : _confirmCall;

        final Widget child;
        if (blocked != null) {
          child = KeyedSubtree(
            key: ValueKey('blocked-${blocked.url}'),
            child: BlockedLinkView(
              url: blocked.url,
              message: blocked.message,
              onBack: _closeBlockedLink,
              onCallGuardian: widget.onCallGuardian,
              showClose: !widget.asScreen,
            ),
          );
        } else if (active != null) {
          child = KeyedSubtree(
            key: ValueKey('thread-${active.senderPhone}'),
            child: _ConversationThreadView(
              conversation: active,
              messages: _visible(active),
              now: now,
              showRiskWarnings: widget.showRiskWarnings,
              onBack: _closeConversation,
              onOpenBlockedLink: _openBlockedLink,
              onDelete: _deleteMessage,
              onTapPhone: onTapPhone,
              onCallGuardian: widget.onCallGuardian,
            ),
          );
        } else {
          child = KeyedSubtree(
            key: const ValueKey('conversation-list'),
            child: _ConversationListView(
              conversations: conversations,
              now: now,
              showRiskWarnings: widget.showRiskWarnings,
              onSelectConversation: (conv) => _openConversation(conv.senderPhone),
              onCompose: widget.onSendSms == null
                  ? null
                  : () => openSmsComposeSheet(
                      context,
                      onSendSms: widget.onSendSms!,
                      recipients: widget.composeRecipients ?? defaultSmsRecipients,
                      initialSenderPhone: widget.composeDefaultPhone ?? '02-0000-1332',
                      initialSenderName: widget.composeDefaultName ?? '',
                    ),
            ),
          );
        }

        return PopScope(
          canPop: !widget.asScreen || (blocked == null && active == null),
          onPopInvokedWithResult: (didPop, _) {
            if (didPop) return;
            if (blocked != null) {
              _closeBlockedLink();
            } else if (active != null) {
              _closeConversation();
            }
          },
          child: AnimatedSwitcher(
            duration: reduceMotion ? Duration.zero : const Duration(milliseconds: 180),
            child: child,
          ),
        );
      },
    );
  }

  /// 지우지 않은 문자 (시간순).
  List<SmsMessage> _visible(SmsConversation conv) {
    final sorted = sortSmsMessagesChronological(conv.messages);
    final all = sorted.isNotEmpty
        ? sorted
        : (conv.lastMessage.body.isNotEmpty ? [conv.lastMessage] : const <SmsMessage>[]);
    return [for (final m in all) if (!_hidden.contains(m.id)) m];
  }
}

/// "시연용 화면" 꼬리표 (Figma).
class _DemoTag extends StatelessWidget {
  const _DemoTag();

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(color: c.soft, borderRadius: BorderRadius.circular(99)),
        child: Text('시연용 화면', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: c.muted)),
      ),
    );
  }
}

/// 화면 머리: 시연용 꼬리표, [뒤로], 제목, 오른쪽 버튼.
class _Header extends StatelessWidget {
  final Widget title;
  final VoidCallback? onBack;
  final Widget? trailing;

  const _Header({required this.title, this.onBack, this.trailing});

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    return Container(
      color: c.card,
      padding: const EdgeInsets.fromLTRB(16, 10, 6, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _DemoTag(),
          ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 57),
            child: Row(
              children: [
                if (onBack != null)
                  _IconAction(
                    key: const ValueKey('conversation-back-button'),
                    icon: Icons.chevron_left_rounded,
                    label: '뒤로',
                    size: 30,
                    onTap: onBack!,
                  ),
                Expanded(child: title),
                ?trailing,
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _IconAction extends StatelessWidget {
  final IconData icon;
  final String label;
  final double size;
  final Color? color;
  final VoidCallback onTap;

  const _IconAction({super.key, required this.icon, required this.label, required this.onTap, this.size = 24, this.color});

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: label,
      child: Semantics(
        button: true,
        label: label,
        onTap: onTap,
        excludeSemantics: true,
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 57, minHeight: 57),
            child: Center(child: Icon(icon, size: size, color: color ?? context.fb.ink)),
          ),
        ),
      ),
    );
  }
}

/// Figma 1단계 "문자": 검색, 받은 문자, 위험 문자 알림 띠, 대화 카드.
class _ConversationListView extends StatefulWidget {
  final List<SmsConversation> conversations;
  final DateTime now;
  final bool showRiskWarnings;
  final ValueChanged<SmsConversation> onSelectConversation;
  final VoidCallback? onCompose;

  const _ConversationListView({
    required this.conversations,
    required this.now,
    this.showRiskWarnings = true,
    required this.onSelectConversation,
    this.onCompose,
  });

  @override
  State<_ConversationListView> createState() => _ConversationListViewState();
}

class _ConversationListViewState extends State<_ConversationListView> {
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    final q = _query.trim();
    final shown = [
      for (final conv in widget.conversations)
        if (q.isEmpty || conv.displaySender.contains(q) || conv.senderPhone.contains(q) || conv.lastMessage.body.contains(q)) conv,
    ];
    final danger = widget.showRiskWarnings ? widget.conversations.where((c) => c.hasDanger).firstOrNull : null;
    final children = <Widget>[
      TextField(
        onChanged: (v) => setState(() => _query = v),
        style: FbText.body(c).copyWith(color: c.ink),
        decoration: InputDecoration(
          hintText: '문자 검색',
          prefixIcon: Icon(Icons.search_rounded, color: c.muted),
          filled: true,
          fillColor: c.soft,
          isDense: true,
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
        ),
      ),
      const SizedBox(height: 16),
      Text('받은 문자', style: FbText.note(c)),
      const SizedBox(height: 8),
      if (danger != null && q.isEmpty) ...[
        Semantics(
          button: true,
          child: InkWell(
            borderRadius: BorderRadius.circular(16),
            onTap: () => widget.onSelectConversation(danger),
            child: FbAccentCard(
              color: c.redSoft,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              child: Row(
                children: [
                  ExcludeSemantics(child: Icon(Icons.verified_user_outlined, size: 18, color: c.blue)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '위험한 문자가 도착했어요',
                      style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.redStrong),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(height: 10),
      ],
      if (shown.isEmpty)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 40),
          child: Center(child: Text(q.isEmpty ? '받은 문자가 없어요' : '찾는 문자가 없어요', style: FbText.body(c))),
        ),
      for (final conv in shown) ...[
        _ConversationCard(
          key: ValueKey('conv-${conv.senderPhone}'),
          conversation: conv,
          now: widget.now,
          showRiskWarnings: widget.showRiskWarnings,
          onTap: () => widget.onSelectConversation(conv),
        ),
        const SizedBox(height: 10),
      ],
    ];
    final bottom = MediaQuery.paddingOf(context).bottom + 16;
    return ColoredBox(
      color: c.bg,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final header = _Header(
            title: Semantics(
              header: true,
              child: Padding(
                padding: const EdgeInsets.only(left: 4),
                child: Text('문자', style: FbText.greet(c)),
              ),
            ),
            trailing: widget.onCompose == null
                ? null
                : _IconAction(
                    key: const ValueKey('sms-compose-button'),
                    icon: Icons.edit_outlined,
                    label: '새 메시지',
                    color: c.blue,
                    onTap: widget.onCompose!,
                  ),
          );
          if (!constraints.hasBoundedHeight) {
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                header,
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
                ),
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              header,
              Expanded(
                child: ListView(padding: EdgeInsets.fromLTRB(16, 12, 16, bottom), children: children),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// 대화 카드: 이름·시각, 미리보기 두 줄, 위험·주의 꼬리표(아이콘 + 글자).
class _ConversationCard extends StatelessWidget {
  final SmsConversation conversation;
  final DateTime now;
  final bool showRiskWarnings;
  final VoidCallback onTap;

  const _ConversationCard({super.key, required this.conversation, required this.now, this.showRiskWarnings = true, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    final conv = conversation;
    final danger = showRiskWarnings && conv.hasDanger;
    final caution = showRiskWarnings && !danger && (conv.messages.any((m) => m.isCaution) || conv.lastMessage.isCaution);
    final hasLink = conv.messages.any((m) => m.links.isNotEmpty) || conv.lastMessage.links.isNotEmpty;
    final tag = danger ? (hasLink ? '위험 문자 · 링크 포함' : '위험 문자') : (caution ? '주의가 필요한 문자' : null);
    final whenText = formatSmsListWhen(conv.lastMessage.at, now);
    return Semantics(
      button: true,
      label: '${conv.displaySender}${tag == null ? '' : ', $tag'}, $whenText, ${conv.lastMessage.body}',
      onTap: onTap,
      excludeSemantics: true,
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        child: FbCard(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  if (danger) ...[
                    Container(width: 8, height: 8, decoration: BoxDecoration(color: c.blue, shape: BoxShape.circle)),
                    const SizedBox(width: 6),
                  ],
                  if (conv.senderName.trim().isEmpty) ...[
                    Icon(Icons.person_rounded, size: 18, color: c.muted),
                    const SizedBox(width: 4),
                  ],
                  Expanded(
                    child: Text(
                      conv.displaySender,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: c.ink),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(whenText, style: FbText.small(c)),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                conv.lastMessage.body,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 14.5, height: 1.45, color: c.ink2),
              ),
              if (tag != null) ...[
                const SizedBox(height: 6),
                Row(
                  children: [
                    Icon(Icons.warning_amber_rounded, size: 14, color: danger ? c.redStrong : c.warningStrong),
                    const SizedBox(width: 4),
                    Flexible(
                      child: Text(
                        tag,
                        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: danger ? c.redStrong : c.warningStrong),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Figma 1단계 대화: "핑거벨 · 위험한 문자예요" 띠, 말풍선, 왜 위험할까요?, [이 문자 지우기], 링크는 열지 않을게요.
class _ConversationThreadView extends StatelessWidget {
  final SmsConversation conversation;
  final List<SmsMessage> messages;
  final DateTime now;
  final bool showRiskWarnings;
  final VoidCallback onBack;
  final void Function(SmsMessage message, String url) onOpenBlockedLink;
  final ValueChanged<SmsMessage> onDelete;
  final ValueChanged<String>? onTapPhone;
  final VoidCallback? onCallGuardian;

  const _ConversationThreadView({
    required this.conversation,
    required this.messages,
    required this.now,
    this.showRiskWarnings = true,
    required this.onBack,
    required this.onOpenBlockedLink,
    required this.onDelete,
    this.onTapPhone,
    this.onCallGuardian,
  });

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    final conv = conversation;
    final danger = showRiskWarnings && messages.any((m) => m.isDanger);
    final caution = showRiskWarnings && !danger && messages.any((m) => m.isCaution);
    final bottom = MediaQuery.paddingOf(context).bottom + 24;

    final header = _Header(
      onBack: onBack,
      title: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 6,
        children: [
          Semantics(
            header: true,
            child: Text(conv.displaySender, style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: c.ink)),
          ),
          if (conv.senderName.trim().isNotEmpty && conv.senderPhone.trim().isNotEmpty)
            Text(conv.senderPhone, style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: c.ink2)),
        ],
      ),
      trailing: onTapPhone != null && conv.senderPhone.trim().isNotEmpty
          ? _IconAction(
              key: const ValueKey('conversation-call-button'),
              icon: Icons.phone_outlined,
              label: '전화',
              color: c.blue,
              onTap: () => onTapPhone!(conv.senderPhone),
            )
          : null,
    );

    final children = <Widget>[
      if (danger || caution) ...[
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            color: danger ? c.redSoft : c.warningSoft,
            borderRadius: BorderRadius.circular(12),
            border: c.cardBorder != null ? Border.all(color: c.cardBorder!, width: 1.5) : null,
          ),
          child: Row(
            children: [
              ExcludeSemantics(child: Icon(Icons.verified_user_outlined, size: 17, color: c.blue)),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  danger ? '핑거벨 · 위험한 문자예요' : '핑거벨 · 확인이 필요한 문자예요',
                  style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w800, color: danger ? c.redStrong : c.warningStrong),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
      ],
      for (var i = 0; i < messages.length; i++) ...[
        if (shouldShowThreadTimestamp(messages, i))
          Padding(
            padding: EdgeInsets.only(top: i == 0 ? 0 : 12, bottom: 8),
            child: Text(formatSmsThreadWhen(messages[i].at, now), style: FbText.small(c)),
          ),
        SmsBubble(
          key: ValueKey('sms-${messages[i].id}'),
          message: messages[i],
          now: now,
          showRiskWarnings: showRiskWarnings,
          onTapLink: (url) => onOpenBlockedLink(messages[i], url),
          onTapPhone: onTapPhone,
          onCallGuardian: onCallGuardian,
          onDelete: () => onDelete(messages[i]),
          onKeepLinkClosed: onBack,
        ),
        if (i + 1 < messages.length) const SizedBox(height: 10),
      ],
    ];

    return ColoredBox(
      color: c.bg,
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (!constraints.hasBoundedHeight) {
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                header,
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
                ),
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              header,
              Expanded(child: ListView(padding: EdgeInsets.fromLTRB(16, 12, 16, bottom), children: children)),
            ],
          );
        },
      ),
    );
  }
}

/// 위험 문자의 링크를 눌렀을 때 뜨는 차단 화면 (기획서 5.2, 7.3, Figma 1단계 "핑거벨 · 링크 보호").
/// 어떤 경우에도 외부 브라우저로 열지 않습니다. [왜 위험한지 다시 보기]로 차단한 주소와 이유를 펼칩니다.
class BlockedLinkView extends StatefulWidget {
  final String url;
  final SmsMessage message;
  final VoidCallback onBack;
  final VoidCallback? onCallGuardian;
  final bool showClose;

  const BlockedLinkView({
    super.key,
    required this.url,
    required this.message,
    required this.onBack,
    this.onCallGuardian,
    this.showClose = true,
  });

  @override
  State<BlockedLinkView> createState() => _BlockedLinkViewState();
}

class _BlockedLinkViewState extends State<BlockedLinkView> {
  final _focus = FocusNode();
  bool _why = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    final reasonTitle = widget.message.explanation.isNotEmpty
        ? widget.message.explanation
        : '사기 사이트나 악성 앱 설치로 이어질 수 있는 위험한 링크예요.';
    final reasons = widget.message.reasons.isNotEmpty
        ? widget.message.reasons
        : const ['문자 속 인터넷 주소는 공식 기관 주소가 아닐 수 있어요'];
    final bottom = MediaQuery.paddingOf(context).bottom + 28;

    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            ExcludeSemantics(child: Icon(Icons.verified_user_outlined, size: 16, color: c.blue)),
            const SizedBox(width: 6),
            Expanded(
              child: Text('핑거벨 · 링크 보호', style: TextStyle(fontSize: 13.2, fontWeight: FontWeight.w700, color: c.blueStrong)),
            ),
            if (widget.showClose)
              _IconAction(icon: Icons.close_rounded, label: '닫기', onTap: () => Navigator.of(context).maybePop()),
          ],
        ),
        Focus(
          focusNode: _focus,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 36),
            child: Column(
              children: [
                ExcludeSemantics(
                  child: Container(
                    width: 120,
                    height: 120,
                    decoration: BoxDecoration(
                      color: Colors.white,
                      shape: BoxShape.circle,
                      border: c.cardBorder != null ? Border.all(color: c.cardBorder!, width: 2) : null,
                    ),
                    child: Icon(Icons.gpp_bad_outlined, size: 58, color: c.blue),
                  ),
                ),
                const SizedBox(height: 24),
                Semantics(
                  liveRegion: true,
                  child: Text(
                    '위험한 링크를 막았어요',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 26, fontWeight: FontWeight.w800, height: 1.35, letterSpacing: -.6, color: c.ink),
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  '개인정보를 입력하지 마세요.\n공식 금융기관에 직접 확인해요.',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 16, height: 1.55, color: c.ink2),
                ),
              ],
            ),
          ),
        ),
        FbButton('안전하게 닫기', onPressed: widget.onBack),
        const SizedBox(height: 4),
        FbTextButton('왜 위험한지 다시 보기', color: c.blue, fontSize: 15.5, onPressed: () => setState(() => _why = !_why)),
        if (_why) ...[
          const SizedBox(height: 8),
          FbCard(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('차단한 주소', style: FbText.small(c)),
                Text(widget.url, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: c.ink)),
                const SizedBox(height: 12),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Semantics(label: '위험 경고', child: Icon(Icons.warning_amber_rounded, size: 19, color: c.redStrong)),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        reasonTitle,
                        style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, height: 1.45, color: c.redStrong),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                for (final r in reasons) BulletText(r, style: TextStyle(fontSize: 13.4, height: 1.6, color: c.ink2)),
              ],
            ),
          ),
        ],
        const SizedBox(height: 12),
        FraudHelpButton(onCallGuardian: widget.onCallGuardian),
      ],
    );

    return ColoredBox(
      color: c.redSoft,
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (!constraints.hasBoundedHeight) {
            return Padding(padding: const EdgeInsets.fromLTRB(20, 16, 20, 28), child: body);
          }
          // AnimatedSwitcher는 느슨한 제약을 주므로 화면 전체를 분홍으로 채우도록 크기를 고정합니다.
          return SizedBox.expand(
            child: SingleChildScrollView(padding: EdgeInsets.fromLTRB(20, 16, 20, bottom), child: body),
          );
        },
      ),
    );
  }
}
