import 'package:core_family/core_family.dart';
import 'package:core_family/testing.dart';
import 'package:core_shell/core_shell.dart';
import 'package:core_ui/core_ui.dart';
import 'package:feature_guardian/feature_guardian.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';

Future<(FakeFamilyRepository, FamilyCubit)> pump(WidgetTester tester, Widget Function(FamilySnapshot) view,
    {Map<String, dynamic>? snapshot}) async {
  tester.view.physicalSize = const Size(420, 1600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final repo = FakeFamilyRepository(snapshot);
  final family = FamilyCubit(repo, pollInterval: null);
  await family.start();
  await tester.pumpWidget(
    MultiBlocProvider(
      providers: [BlocProvider.value(value: family), BlocProvider(create: (_) => ShellCubit())],
      child: MaterialApp(
        theme: FbTheme.build(),
        home: Scaffold(
          body: SingleChildScrollView(
            child: BlocBuilder<FamilyCubit, FamilyState>(builder: (_, s) => view(s.data)),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  return (repo, family);
}

void main() {
  testWidgets('home shows the Figma hold alert; evidence sheet shows AI reasons and release/extend', (tester) async {
    final (repo, _) = await pump(
      tester,
      (d) => GuardianHomeView(data: d),
      snapshot: demoSnapshotJson(requests: [pendingTransferJson()]),
    );
    expect(find.text('보호자 알림'), findsOneWidget);
    expect(find.text('어머니 이정민님께 송금 시도가 보류됐어요'), findsOneWidget);
    expect(find.text('이정민님께 송금 · 500,000원'), findsOneWidget);
    expect(find.textContaining('먼저 어머니와 통화해 주세요.'), findsOneWidget);
    expect(find.text('해제'), findsNothing);

    await tester.tap(find.text('근거 보기'));
    await tester.pumpAndSettle();
    expect(find.text('위험 근거'), findsOneWidget);
    expect(find.text('처음 보내는 계좌예요'), findsOneWidget);
    await tester.tap(find.text('연장'));
    await tester.pumpAndSettle();
    expect(repo.calls, contains('extend:req-1'));

    await tester.tap(find.text('근거 보기'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('해제'));
    await tester.pumpAndSettle();
    expect(find.textContaining('어떻게 할까요?'), findsOneWidget);
    await tester.tap(find.text('보류 해제(바로 진행)'));
    await tester.pumpAndSettle();
    expect(repo.calls, contains('decide:req-1:approve'));
  });

  testWidgets('home and manage show caution mode status and release button', (tester) async {
    final (repo, _) = await pump(
      tester,
      (d) => GuardianHomeView(data: d),
      snapshot: demoSnapshotJson(seniorCautionMode: true),
    );
    expect(find.text('어머니 김순자 · 주의 모드 작동 중'), findsOneWidget);
    expect(find.text('주의 모드 해제'), findsOneWidget);

    await tester.tap(find.text('주의 모드 해제'));
    await tester.pump();
    await tester.pump();
    expect(repo.calls, contains('releaseCautionMode:senior'));
  });

  testWidgets('home says everyone is safe without requests', (tester) async {
    await pump(tester, (d) => GuardianHomeView(data: d));
    expect(find.textContaining('가족 모두 안전해요'), findsOneWidget);
    expect(find.text('어머니 김순자'), findsOneWidget);
  });

  testWidgets('manage view unfreezes and changes modes', (tester) async {
    final (repo, _) = await pump(tester, (d) => GuardianManageView(data: d), snapshot: demoSnapshotJson(seniorFrozen: true));
    expect(find.text('출금 동결 중'), findsOneWidget);
    await tester.tap(find.text('지금 동결 해제'));
    await tester.pump();
    expect(repo.calls, contains('unfreeze:senior'));

    await tester.tap(find.text('일반').last);
    await tester.pump();
    expect(repo.calls, contains('mode:child:normal:guardian'));
  });
}
