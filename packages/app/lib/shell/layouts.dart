import 'package:core_family/core_family.dart';
import 'package:core_shell/core_shell.dart';
import 'package:core_ui/core_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../views/view_for.dart';
import 'banners.dart';

typedef NavEntry = (AppTab tab, String label, IconData icon);

// Figma 하단 메뉴: 어르신 홈·은행·설정, 보호자 홈·기록·알림·설정.
// 아이는 시안에 없어 어르신 메뉴에 안심 모드(안심)만 더합니다.
List<NavEntry> navFor(Persona p) => switch (p) {
  Persona.senior => const [
    (AppTab.home, '홈', FbIcons.home),
    (AppTab.bank, '은행', FbIcons.bank),
    (AppTab.settings, '설정', FbIcons.gear),
  ],
  Persona.child => const [
    (AppTab.home, '홈', FbIcons.home),
    (AppTab.bank, '은행', FbIcons.bank),
    (AppTab.safety, '안심', FbIcons.shield),
    (AppTab.settings, '설정', FbIcons.gear),
  ],
  Persona.guardian => const [
    (AppTab.home, '홈', FbIcons.home),
    (AppTab.history, '기록', FbIcons.history),
    (AppTab.alerts, '알림', FbIcons.bell),
    (AppTab.settings, '설정', FbIcons.gear),
  ],
};

/// 하단 메뉴에 없는 화면은 들어온 메뉴를 켜 둡니다 (거래 내역 → 은행, 가족 관리 → 홈 등).
AppTab navTabFor(Persona p, AppTab tab) => switch ((p, tab)) {
  (Persona.guardian, AppTab.safety) => AppTab.home,
  (Persona.guardian, AppTab.bank) => AppTab.settings,
  (_, AppTab.history || AppTab.alerts) when p != Persona.guardian => AppTab.bank,
  (Persona.senior, AppTab.safety) => AppTab.settings,
  _ => tab,
};

/// 시연 사용자 전환 (어르신 / 아이 / 보호자). 시안의 상단 막대에는 없어 설정에 둡니다.
class PersonaSwitch extends StatelessWidget {
  const PersonaSwitch({super.key});

  @override
  Widget build(BuildContext context) {
    final persona = context.select((ShellCubit s) => s.state.persona);
    final shell = context.read<ShellCubit>();
    return Semantics(
      label: '시연할 사용자 선택',
      child: FbSegmented<Persona>(
        options: [for (final p in Persona.values) (p, p.label)],
        value: persona,
        onChanged: (p) => shell.goto(p, AppTab.home),
      ),
    );
  }
}

/// 알림 종 (확인할 것이 있으면 빨간 점). Figma TopAppBar처럼 아이콘만 보이고, 읽기 라벨을 붙입니다.
class BellButton extends StatelessWidget {
  const BellButton({super.key});

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    final shell = context.watch<ShellCubit>().state;
    final data = context.watch<FamilyCubit>().state.snapshot;
    final memberId = shell.memberId;
    final dot = data != null &&
        (memberId == null ? data.pending().isNotEmpty : (data.memberOrNull(memberId)?.notices.isNotEmpty ?? false));
    void openAlerts() => context.read<ShellCubit>().switchTab(memberId == null ? AppTab.alerts : AppTab.history);
    return Tooltip(
      message: dot ? '새 알림 있음' : '알림 확인',
      child: Semantics(
        button: true,
        label: dot ? '새 알림 있음' : '알림 확인',
        onTap: openAlerts,
        excludeSemantics: true,
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: openAlerts,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 57, minHeight: 57),
            child: Center(
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  Icon(FbIcons.bell, color: c.ink, size: 24),
                  if (dot)
                    Positioned(
                      top: 1,
                      right: 2,
                      child: Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(color: c.red, shape: BoxShape.circle),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 배너 + 지금 탭의 화면.
class ShellBody extends StatelessWidget {
  final String serverAddress;
  const ShellBody({super.key, required this.serverAddress});

  @override
  Widget build(BuildContext context) {
    final shell = context.watch<ShellCubit>().state;
    final family = context.watch<FamilyCubit>().state;
    final banner = bannerFor(context, shell, family);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (banner != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 6, top: 2),
            child: banner,
          ),
        KeyedSubtree(
          key: ValueKey('${shell.persona.name}-${shell.tab.name}'),
          child: viewFor(context, shell, family.data, serverAddress: serverAddress),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------- 모바일 (1단 + 하단 메뉴)
class MobileLayout extends StatefulWidget {
  final String serverAddress;
  const MobileLayout({super.key, required this.serverAddress});

  @override
  State<MobileLayout> createState() => _MobileLayoutState();
}

class _MobileLayoutState extends State<MobileLayout> {
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    final shell = context.watch<ShellCubit>().state;
    final navTab = navTabFor(shell.persona, shell.tab);
    return BlocListener<ShellCubit, ShellState>(
      listenWhen: (a, b) => a.tab != b.tab || a.persona != b.persona,
      listener: (_, _) {
        if (_scroll.hasClients) _scroll.jumpTo(0);
      },
      child: Scaffold(
        backgroundColor: c.bg,
        body: Column(
          children: [
            Container(
              decoration: BoxDecoration(
                color: c.card,
                border: Border(bottom: BorderSide(color: c.cardBorder ?? c.line)),
              ),
              padding: EdgeInsets.fromLTRB(16, MediaQuery.paddingOf(context).top, 4, 0),
              // Figma TopAppBar: 왼쪽 방패 + 핑거벨, 오른쪽 알림 종.
              child: const Row(
                children: [
                  Brand(),
                  Spacer(),
                  BellButton(),
                ],
              ),
            ),
            Expanded(
              child: SingleChildScrollView(
                controller: _scroll,
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
                child: ShellBody(serverAddress: widget.serverAddress),
              ),
            ),
          ],
        ),
        bottomNavigationBar: Container(
          decoration: BoxDecoration(
            color: c.card,
            border: Border(top: BorderSide(color: c.cardBorder ?? c.line)),
          ),
          child: SafeArea(
            top: false,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 64),
              child: Row(
                children: [
                  for (final (tab, label, icon) in navFor(shell.persona))
                    Expanded(
                      child: _BottomNavItem(
                        label: label,
                        icon: icon,
                        selected: navTab == tab,
                        onTap: () => context.read<ShellCubit>().switchTab(tab),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _BottomNavItem extends StatelessWidget {
  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  const _BottomNavItem({required this.label, required this.icon, required this.selected, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final c = context.fb;
    final color = selected ? c.blue : c.navIdle;
    return Semantics(
      selected: selected,
      button: true,
      label: label,
      onTap: onTap,
      excludeSemantics: true,
      child: InkResponse(
        onTap: onTap,
        radius: 36,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 2),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 23, color: color),
              const SizedBox(height: 4),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11.5, fontWeight: selected ? FontWeight.w800 : FontWeight.w600, color: color),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
