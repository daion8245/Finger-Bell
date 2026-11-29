import 'package:core_family/core_family.dart';
import 'package:core_shell/core_shell.dart';
import 'package:core_ui/core_ui.dart';
import 'package:feature_guardian/feature_guardian.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../app_links.dart';
import 'bank_view.dart';
import 'easy_home.dart';
import 'member_history.dart';
import 'member_home.dart';
import 'member_safety.dart';
import 'settings_view.dart';

/// 사용자 × 탭 → 화면 (Figma: 어르신 홈·은행·설정, 보호자 홈·기록·알림·설정).
/// 쉬운 화면은 설정에서 켜며, 켜면 홈이 큰 버튼 화면으로 바뀝니다.
Widget viewFor(BuildContext context, ShellState shell, FamilySnapshot data, {required String serverAddress}) {
  final memberId = shell.memberId;
  if (shell.tab == AppTab.settings) return SettingsView(serverAddress: serverAddress);

  if (memberId == null) {
    final me = data.guardian.banking;
    void callMember(Member m) =>
        AppLinks.openCall(context.read<ShellCubit>(), peer: m.id);
    return switch (shell.tab) {
      AppTab.home => shell.prefs.easyMode
          ? EasyGuardianHome(data: data, onCallMember: callMember)
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                GuardianHomeView(data: data, onCallMember: callMember),
                const SizedBox(height: 12),
                const FraudHelpButton(),
              ],
            ),
      AppTab.history => GuardianRecordsView(data: data, onCallMember: callMember),
      AppTab.alerts => GuardianAlertsView(data: data, onCallMember: callMember),
      AppTab.bank when me != null => BankView(member: me),
      _ => GuardianManageView(data: data, onCallMember: callMember),
    };
  }
  final member = data.member(memberId);
  return switch (shell.tab) {
    AppTab.home => shell.prefs.easyMode
        ? EasyMemberHome(member: member, data: data)
        : (member.isChild ? ChildHome(member: member, data: data) : SeniorHome(member: member, data: data)),
    AppTab.bank => BankView(member: member),
    AppTab.history || AppTab.alerts => MemberHistory(member: member),
    _ => MemberSafety(member: member, data: data),
  };
}
