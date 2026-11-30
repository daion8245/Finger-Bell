import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:core_family/core_family.dart';
import 'package:core_family/testing.dart';
import 'package:core_shell/core_shell.dart';
import 'package:core_ui/core_ui.dart';
import 'package:feature_call/feature_call.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:record/record.dart';

class _FakeAudioRecorder implements AudioRecorder {
  String? _currentPath;
  int startCount = 0;
  bool disposed = false;
  StreamController<Uint8List>? streamCtrl;

  @override
  Future<bool> hasPermission({bool request = true}) async => true;

  @override
  Future<void> start(RecordConfig config, {required String path}) async {
    startCount += 1;
    _currentPath = path;
    await File(path).writeAsBytes(const <int>[1, 2, 3, 4]);
  }

  @override
  Future<Stream<Uint8List>> startStream(RecordConfig config) async {
    if (streamCtrl == null) {
      throw UnsupportedError('stream not configured in this test');
    }
    return streamCtrl!.stream;
  }

  @override
  Future<String?> stop() async {
    final p = _currentPath;
    _currentPath = null;
    await streamCtrl?.close();
    return p;
  }

  @override
  Future<void> dispose() async {
    disposed = true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<(FakeFamilyRepository, FamilyCubit, ShellCubit)> pumpCallWidget(
  WidgetTester tester,
  Widget child, {
  Map<String, dynamic>? snapshot,
}) async {
  tester.view.physicalSize = const Size(420, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);

  final repo = FakeFamilyRepository(snapshot ?? demoSnapshotJson());
  final family = FamilyCubit(repo, pollInterval: null);
  await family.start();
  final shell = ShellCubit();
  addTearDown(family.close);
  addTearDown(shell.close);

  await tester.pumpWidget(
    MultiBlocProvider(
      providers: [
        BlocProvider.value(value: family),
        BlocProvider.value(value: shell),
      ],
      child: MaterialApp(
        theme: FbTheme.build(),
        home: Scaffold(
          body: SingleChildScrollView(child: child),
        ),
      ),
    ),
  );
  await tester.pump();
  return (repo, family, shell);
}

Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  testWidgets('dialing transitions from outgoing ringing to active call screen, ticks elapsed timer, toggles mute/speaker, and starts chunk recorder', (tester) async {
    final rtc = NoopRtcPeerSession();
    final recorder = NoopChunkRecorder();
    final (repo, family, _) = await pumpCallWidget(
      tester,
      CallSheet(
        localParticipantId: 'senior',
        callerId: 'senior',
        calleeId: 'counterpart',
        peerPhone: '02-0000-1332',
        peerName: '금융감독원 민원실(사칭)',
        rtcSession: rtc,
        chunkRecorder: recorder,
      ),
    );
    await settle(tester);

    expect(repo.calls, contains('startCall:senior:counterpart:02-0000-1332'));
    expect(find.text('발신 중…'), findsOneWidget);
    expect(find.text('금융감독원 민원실(사칭)'), findsOneWidget);
    expect(find.text('02-0000-1332'), findsNothing);
    expect(find.text('AI 실시간 보이스피싱 감지 작동 중'), findsNothing);
    expect(rtc.startedAsCaller, isTrue);
    expect(recorder.started, isFalse);

    final callId = family.state.data.activeCall!.id;
    await family.answerCall(callId);
    await settle(tester);

    expect(find.text('00:00'), findsOneWidget);
    expect(recorder.started, isTrue);

    // answeredAt 기준 경과 시간(예: 03:12)을 표시합니다.
    final serverNow = DateTime.now().toUtc();
    repo.snapshotJson['server_time'] = serverNow.toIso8601String();
    final activeMap = repo.snapshotJson['active_call'] as Map<String, dynamic>;
    activeMap['answered_at'] = serverNow
        .subtract(const Duration(minutes: 3, seconds: 12, milliseconds: 500))
        .toIso8601String();
    await family.refresh();
    await settle(tester);
    expect(find.text('03:12'), findsOneWidget);

    await tester.tap(find.text('음소거'));
    await tester.pump();
    expect(rtc.muted, isTrue);

    await tester.tap(find.text('스피커'));
    await tester.pump();
    expect(rtc.speakerphoneEnabled, isTrue);

    await tester.tap(find.text('음소거'));
    await tester.pump();
    expect(rtc.muted, isFalse);
  });

  testWidgets('recording failure shows voice analysis unavailable text without dropping the call', (tester) async {
    final rtc = NoopRtcPeerSession();
    final recorder = NoopChunkRecorder(simulateFailure: true);
    final (_, family, _) = await pumpCallWidget(
      tester,
      CallSheet(
        localParticipantId: 'senior',
        callerId: 'senior',
        calleeId: 'counterpart',
        peerPhone: '02-0000-1332',
        rtcSession: rtc,
        chunkRecorder: recorder,
      ),
    );
    await settle(tester);

    final callId = family.state.data.activeCall!.id;
    await family.answerCall(callId);
    await settle(tester);

    expect(find.text('00:00'), findsOneWidget);
    expect(find.text('음성 분석을 쓸 수 없어요'), findsOneWidget);
    expect(rtc.closed, isFalse);
  });

  testWidgets('call warning event displays big warning banner, easy explanation, and hangup button', (tester) async {
    final rtc = NoopRtcPeerSession();
    final recorder = NoopChunkRecorder();
    final (repo, family, shell) = await pumpCallWidget(
      tester,
      CallSheet(
        localParticipantId: 'senior',
        callerId: 'senior',
        calleeId: 'counterpart',
        peerPhone: '02-0000-1332',
        rtcSession: rtc,
        chunkRecorder: recorder,
      ),
    );
    final feedbacks = <FeedbackRequest>[];
    final sub = shell.feedback.listen(feedbacks.add);
    addTearDown(sub.cancel);
    await settle(tester);

    final callId = family.state.data.activeCall!.id;
    await family.answerCall(callId);
    await settle(tester);

    const explanation = '기관을 사칭하거나 적금 해지·안전계좌 이체를 요구하는 보이스피싱 의심 통화예요. 지금 바로 통화를 끊으세요.';
    repo.emitEvent(
      FamilyEvent(
        type: 'call_warning',
        message: explanation,
        memberId: 'senior',
        callId: callId,
        level: 'danger',
        explanation: explanation,
        reasons: const ['공공·금융기관 사칭 의심 표현(금융감독원)이 나왔어요'],
      ),
    );
    await settle(tester);

    expect(find.text('사기 전화일 수\n있어요!'), findsOneWidget);
    expect(find.text(explanation), findsOneWidget);
    expect(find.text('통화 끊기'), findsWidgets);
    expect(feedbacks, isNotEmpty);
    expect(feedbacks.last.message, contains(explanation));
    expect(feedbacks.last.vibrate, callWarningVibration);

    await tester.tap(find.text('통화 끊기').first);
    await settle(tester);
    expect(repo.calls, contains('endCall:$callId'));
  });

  testWidgets('counterpart screen displays notice and sends scam and normal script sentences', (tester) async {
    final (repo, family, _) = await pumpCallWidget(
      tester,
      CounterpartSheet(
        rtcSession: NoopRtcPeerSession(),
        chunkRecorder: NoopChunkRecorder(),
      ),
    );
    await settle(tester);

    expect(find.text('시연 상대 화면'), findsOneWidget);
    expect(find.text('음성인식 없이 문장을 보냅니다'), findsOneWidget);

    // 걸려 온 전화가 있을 때 전화 받기 버튼 표시 및 수신
    final call = await family.startCall(
      callerId: 'senior',
      calleeId: 'counterpart',
      peerPhone: '02-0000-1332',
    );
    await settle(tester);
    expect(find.text('전화 받기'), findsOneWidget);
    await tester.tap(find.text('전화 받기'));
    await settle(tester);
    expect(repo.calls, contains('answerCall:${call.id}'));

    // 정상 대본 문장 보내기 → 경고 없음, 주의 모드 꺼짐 유지
    await tester.ensureVisible(find.byKey(const ValueKey('script-normal-0')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('script-normal-0')));
    await settle(tester);
    expect(repo.calls, contains('sendCallTranscript:${call.id}:low'));
    expect(family.state.data.member('senior').cautionMode, isFalse);

    // 사기 대본 문장 보내기 → 위험 판정, 주의 모드 시작, 보호자 알림 추가
    await tester.ensureVisible(find.byKey(const ValueKey('script-phishing-0')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('script-phishing-0')));
    await settle(tester);
    expect(repo.calls, contains('sendCallTranscript:${call.id}:danger'));
    expect(family.state.data.member('senior').cautionMode, isTrue);
    expect(family.state.data.activeCall?.isDanger, isTrue);
    expect(family.state.data.alerts.any((a) => a.status == 'danger'), isTrue);
  });

  testWidgets('signaling order waits for ready before offer, queues early ICE, and shows connection status', (tester) async {
    final callerRtc = NoopRtcPeerSession();
    final calleeRtc = NoopRtcPeerSession();
    final (repo, family, _) = await pumpCallWidget(
      tester,
      CallSheet(
        localParticipantId: 'senior',
        callerId: 'senior',
        calleeId: 'counterpart',
        peerPhone: '02-0000-1332',
        rtcSession: callerRtc,
        chunkRecorder: NoopChunkRecorder(),
      ),
    );
    await settle(tester);

    final callId = family.state.data.activeCall!.id;
    // 발신 직후에는 offer를 바로 보내지 않고 '음성 연결 중' 상태를 표시합니다.
    expect(find.text(rtcConnectingText), findsNothing);
    expect(repo.sentSignals.where((s) => s['signal_type'] == 'offer'), isEmpty);

    // 원격 설명(setRemoteDescription) 설정 전에 도착한 ICE 후보는 대기열에 모입니다.
    repo.emitRtcSignal({
      'type': 'rtc_signal',
      'call_id': callId,
      'signal_type': 'ice',
      'from': 'counterpart',
      'data': const {'candidate': 'early-ice-1', 'sdpMid': '0', 'sdpMLineIndex': 0},
    });
    await tester.pump();
    expect(callerRtc.pendingIceCandidates, hasLength(1));
    expect(callerRtc.appliedIceCandidates, isEmpty);

    // 받는 쪽이 [전화 받기]로 연결 준비를 마치면 ready 신호를 보내고, 발신 쪽이 offer → 수신 쪽이 answer로 응답합니다.
    final calleeSub = family.rtcSignals.listen(calleeRtc.onSignal);
    addTearDown(calleeSub.cancel);
    await calleeRtc.startAsCallee(
      callId: callId,
      localId: 'counterpart',
      sendSignal: family.sendRtcSignal,
    );
    await settle(tester);

    final signalTypes = repo.sentSignals.map((s) => s['signal_type']).toList();
    expect(signalTypes, containsAllInOrder(['ready', 'offer', 'answer']));
    expect(callerRtc.pendingIceCandidates, isEmpty);
    expect(callerRtc.appliedIceCandidates, hasLength(1));
    expect(find.text(rtcConnectedText), findsNothing);
  });

  testWidgets('rtc connection failure shows failure status while keeping call UI functional', (tester) async {
    final rtc = NoopRtcPeerSession(simulateFailure: true);
    final (repo, family, _) = await pumpCallWidget(
      tester,
      CallSheet(
        localParticipantId: 'senior',
        callerId: 'senior',
        calleeId: 'counterpart',
        peerPhone: '02-0000-1332',
        rtcSession: rtc,
        chunkRecorder: NoopChunkRecorder(),
      ),
    );
    await settle(tester);

    expect(find.text(rtcFailedText), findsOneWidget);
    final callId = family.state.data.activeCall!.id;
    await family.answerCall(callId);
    await settle(tester);

    expect(find.text('00:00'), findsOneWidget);
    expect(find.text(rtcFailedText), findsOneWidget);
    await tester.tap(find.text('종료'));
    await settle(tester);
    expect(repo.calls, contains('endCall:$callId'));
    expect(find.text('통화 종료'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('ending, popping, or dismissing call sheet terminates server call session on all paths', (tester) async {
    final (repo, family, _) = await pumpCallWidget(
      tester,
      CallSheet(
        localParticipantId: 'senior',
        callerId: 'senior',
        calleeId: 'counterpart',
        peerPhone: '02-0000-1332',
        rtcSession: NoopRtcPeerSession(),
        chunkRecorder: NoopChunkRecorder(),
      ),
    );
    await settle(tester);
    final firstCallId = family.state.data.activeCall!.id;

    // 1. 종료 버튼을 누르면 서버 통화 세션을 종료하고 "통화 종료"를 표시합니다.
    await tester.tap(find.text('종료'));
    await settle(tester);
    expect(repo.calls, contains('endCall:$firstCallId'));
    expect(find.text('통화 종료'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));

    // 2. 라우트 뒤로가기(pop) · 위젯 제거(dispose) 시에도 서버 통화 세션을 종료합니다.
    await tester.pumpWidget(const SizedBox.shrink());
    final (_, family2, _) = await pumpCallWidget(
      tester,
      CallSheet(
        localParticipantId: 'senior',
        callerId: 'senior',
        calleeId: 'counterpart',
        peerPhone: '02-0000-1332',
        rtcSession: NoopRtcPeerSession(),
        chunkRecorder: NoopChunkRecorder(),
      ),
    );
    await settle(tester);
    final secondCallId = family2.state.data.activeCall!.id;
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(family2.isCallEnding(secondCallId), isTrue);
  });

  testWidgets('counterpart sheet cleans up rtc on remote hangup without uploading audio and connects a second call', (tester) async {
    final sessions = <NoopRtcPeerSession>[];
    final recorder = NoopChunkRecorder();
    final (repo, family, _) = await pumpCallWidget(
      tester,
      CounterpartSheet(
        rtcSessionFactory: () {
          final s = NoopRtcPeerSession();
          sessions.add(s);
          return s;
        },
        chunkRecorder: recorder,
      ),
    );
    await settle(tester);

    // 첫 번째 통화 수신
    final call1 = await family.startCall(
      callerId: 'senior',
      calleeId: 'counterpart',
      peerPhone: '02-0000-1332',
    );
    await settle(tester);
    await tester.tap(find.text('전화 받기'));
    await settle(tester);
    expect(sessions, hasLength(1));
    expect(sessions.first.startedAsCallee, isTrue);
    // 시연 상대 기기는 서버로 음성을 녹음/업로드하지 않습니다(어르신 기기 로컬 STT가 WebRTC 원격 음성을 직접 처리).
    expect(recorder.started, isFalse);

    // 상대(어르신)가 통화를 끊으면 WebRTC 세션을 즉시 정리합니다.
    await family.endCall(call1.id);
    await settle(tester);
    expect(sessions.first.closed, isTrue);

    // 같은 시연 상대 화면에서 두 번째 통화가 걸려 오면 새 WebRTC 세션을 만들어 연결합니다.
    final call2 = await family.startCall(
      callerId: 'senior',
      calleeId: 'counterpart',
      peerPhone: '02-0000-1332',
    );
    await settle(tester);
    await tester.tap(find.text('전화 받기'));
    await settle(tester);
    expect(sessions, hasLength(2));
    expect(sessions[1].startedAsCallee, isTrue);
    expect(sessions[1].closed, isFalse);
    expect(
      repo.sentSignals.where((s) => s['call_id'] == call2.id && s['signal_type'] == 'ready'),
      isNotEmpty,
    );
  });

  test('RecordChunkRecorder rotates next chunk on schedule without waiting for slow upload', () async {
    final fakeRecorder = _FakeAudioRecorder();
    final recorder = RecordChunkRecorder(
      chunkDuration: const Duration(milliseconds: 45),
      createRecorder: () => fakeRecorder,
    );
    final uploadBlocker = Completer<void>();
    var chunkCalls = 0;
    addTearDown(() async {
      if (!uploadBlocker.isCompleted) uploadBlocker.complete();
      await recorder.stop();
    });

    await recorder.start(
      onChunk: (_, _) async {
        chunkCalls += 1;
        await uploadBlocker.future;
      },
      onFailure: (_) => fail('recorder should not fail'),
    );

    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (fakeRecorder.startCount < 3 || chunkCalls < 2) {
      if (DateTime.now().isAfter(deadline)) {
        fail('Timed out waiting for chunk rotation (startCount=${fakeRecorder.startCount}, chunkCalls=$chunkCalls)');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    // 첫 업로드가 아직 끝나지 않았어도 녹음 회전은 타이머 주기에 맞춰 계속 일어납니다.
    expect(uploadBlocker.isCompleted, isFalse);
    expect(fakeRecorder.startCount, greaterThanOrEqualTo(3));
    expect(chunkCalls, greaterThanOrEqualTo(2));

    uploadBlocker.complete();
    await recorder.stop();
    expect(fakeRecorder.disposed, isTrue);
  });

  testWidgets('live captions show only the other party sentences from call_caption events', (tester) async {
    final (repo, family, _) = await pumpCallWidget(
      tester,
      CallSheet(
        localParticipantId: 'senior',
        callerId: 'senior',
        calleeId: 'counterpart',
        peerPhone: '02-0000-1332',
        rtcSession: NoopRtcPeerSession(),
        chunkRecorder: NoopChunkRecorder(),
      ),
    );
    await settle(tester);
    final callId = family.state.data.activeCall!.id;
    await family.answerCall(callId);
    await settle(tester);
    expect(find.text('실시간 자막'), findsOneWidget);

    repo.emitEvent(FamilyEvent(type: 'call_caption', message: '내 목소리', callId: callId, fromThisDevice: true));
    repo.emitEvent(FamilyEvent(type: 'call_caption', message: '계좌가 범죄에 연루되어 있습니다.', callId: callId));
    repo.emitEvent(FamilyEvent(type: 'call_caption', message: '다른 통화 문장', callId: 'other-call'));
    await settle(tester);

    expect(find.text('내 목소리'), findsNothing);
    expect(find.text('다른 통화 문장'), findsNothing);
    expect(find.text('계좌가 범죄에 연루되어 있습니다.'), findsOneWidget);
    expect(find.textContaining('상대방 · '), findsOneWidget);
    // 시안에 없는 안내 문구는 띄우지 않습니다.
    expect(find.textContaining('시연용'), findsNothing);
  });

  testWidgets('CallSheet shows 통화 종료 briefly and pops back when call ends', (tester) async {
    tester.view.physicalSize = const Size(420, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final repo = FakeFamilyRepository(demoSnapshotJson());
    final family = FamilyCubit(repo, pollInterval: null);
    await family.start();
    final shell = ShellCubit();
    addTearDown(family.close);
    addTearDown(shell.close);

    await tester.pumpWidget(
      MultiBlocProvider(
        providers: [
          BlocProvider.value(value: family),
          BlocProvider.value(value: shell),
        ],
        child: MaterialApp(
          theme: FbTheme.build(),
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () => openCallSheet(
                  context,
                  localParticipantId: 'senior',
                  callerId: 'senior',
                  calleeId: 'counterpart',
                  peerPhone: '02-0000-1332',
                  peerName: '금융감독원 민원실(사칭)',
                  rtcSession: NoopRtcPeerSession(),
                  chunkRecorder: NoopChunkRecorder(),
                  endedAutoCloseDelay: const Duration(milliseconds: 500),
                ),
                child: const Text('통화 열기'),
              ),
            ),
          ),
        ),
      ),
    );
    await settle(tester);

    await tester.tap(find.text('통화 열기'));
    await settle(tester);
    expect(find.byType(CallSheet), findsOneWidget);

    await tester.tap(find.text('종료'));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('통화 종료'), findsOneWidget);
    expect(find.byType(CallSheet), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 400));
    await settle(tester);
    expect(find.byType(CallSheet), findsNothing);
    expect(find.text('통화 열기'), findsOneWidget);
  });

  testWidgets('CounterpartSheet does not show 전화 받기 for outgoing or unrelated family calls', (tester) async {
    final (_, family, _) = await pumpCallWidget(
      tester,
      CounterpartSheet(
        rtcSession: NoopRtcPeerSession(),
        chunkRecorder: NoopChunkRecorder(),
      ),
    );
    await settle(tester);

    // 1. Outgoing call from counterpart -> senior shows 거는 중 and only 통화 끊기
    await family.startCall(
      callerId: 'counterpart',
      calleeId: 'senior',
      peerPhone: '02-0000-1332',
      peerName: '금융감독원 민원실(사칭)',
    );
    await settle(tester);
    expect(find.text('어르신에게 거는 중 (02-0000-1332)'), findsOneWidget);
    expect(find.text('전화 받기'), findsNothing);
    expect(find.text('통화 끊기'), findsOneWidget);

    // 2. Unrelated senior -> guardian call does not hijack CounterpartSheet
    await family.startCall(
      callerId: 'senior',
      calleeId: 'guardian',
      peerPhone: '010-0000-1024',
      peerName: '보호자 김사랑',
    );
    await settle(tester);
    expect(find.text('걸려 온 전화 대기 중'), findsOneWidget);
    expect(find.text('전화 받기'), findsNothing);
  });

  test('RecordChunkRecorder streams fixed PCM16LE frames in real time and respects mute', () async {
    final ctrl = StreamController<Uint8List>();
    final fakeRecorder = _FakeAudioRecorder()..streamCtrl = ctrl;
    final recorder = RecordChunkRecorder(
      pcmFrameBytes: 640,
      createRecorder: () => fakeRecorder,
    );
    final frames = <Uint8List>[];
    addTearDown(() async {
      await recorder.stop();
      if (!ctrl.isClosed) await ctrl.close();
    });

    await recorder.start(
      onChunk: (_, _) async => fail('WAV chunk fallback should not run when PCM stream succeeds'),
      onFailure: (_) => fail('recorder should not fail'),
      onPcmFrame: frames.add,
    );

    ctrl.add(Uint8List(400));
    ctrl.add(Uint8List(400)); // total 800 -> 1 frame (640), 160 buffered
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(frames, hasLength(1));
    expect(frames.first.length, 640);

    recorder.setMuted(true);
    ctrl.add(Uint8List(1280));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(frames, hasLength(1));

    recorder.setMuted(false);
    ctrl.add(Uint8List(640));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(frames, hasLength(2));

    await recorder.stop();
    expect(fakeRecorder.disposed, isTrue);
  });

  testWidgets('live partial captions update in place by utteranceId and finalize cleanly', (tester) async {
    final (repo, family, _) = await pumpCallWidget(
      tester,
      CallSheet(
        localParticipantId: 'senior',
        callerId: 'senior',
        calleeId: 'counterpart',
        peerPhone: '02-0000-1332',
        rtcSession: NoopRtcPeerSession(),
        chunkRecorder: NoopChunkRecorder(),
      ),
    );
    await settle(tester);
    final callId = family.state.data.activeCall!.id;
    await family.answerCall(callId);
    await settle(tester);

    repo.emitEvent(
      FamilyEvent(
        type: 'call_caption',
        message: '여기는 금융감독원',
        callId: callId,
        utteranceId: 'utt-1',
        isPartial: true,
      ),
    );
    await settle(tester);
    expect(find.text('여기는 금융감독원'), findsOneWidget);
    expect(find.textContaining('실시간'), findsWidgets);

    repo.emitEvent(
      FamilyEvent(
        type: 'call_caption',
        message: '여기는 금융감독원 민원실입니다.',
        callId: callId,
        utteranceId: 'utt-1',
        isPartial: false,
      ),
    );
    await settle(tester);
    expect(find.text('여기는 금융감독원'), findsNothing);
    expect(find.text('여기는 금융감독원 민원실입니다.'), findsOneWidget);
  });

  testWidgets('CounterpartSheet never starts server audio recorder when outgoing call to senior is answered', (tester) async {
    final recorder = NoopChunkRecorder();
    final (_, family, _) = await pumpCallWidget(
      tester,
      CounterpartSheet(
        rtcSessionFactory: NoopRtcPeerSession.new,
        chunkRecorder: recorder,
      ),
    );
    await settle(tester);

    await tester.tap(find.text('어르신에게 전화 걸기'));
    await settle(tester);
    expect(recorder.started, isFalse);

    final callId = family.state.data.activeCall!.id;
    await family.answerCall(callId);
    await settle(tester);
    expect(recorder.started, isFalse);
  });

  testWidgets('CallSheet sends every utterance with full history for AI+RAG screening and only warns on danger verdict', (tester) async {
    final analyzer = NoopCallVoiceAnalyzer();
    final (repo, family, _) = await pumpCallWidget(
      tester,
      CallSheet(
        localParticipantId: 'senior',
        callerId: 'senior',
        calleeId: 'counterpart',
        peerPhone: '02-0000-1332',
        rtcSession: NoopRtcPeerSession(),
        voiceAnalyzer: analyzer,
      ),
    );
    await settle(tester);
    final callId = family.state.data.activeCall!.id;
    await family.answerCall(callId);
    await settle(tester);
    expect(analyzer.started, isTrue);

    // 1. 일반 대화도 매 발화마다 1차 AI+RAG 검사로 보내되, 정상이면 경고창을 띄우지 않습니다.
    await analyzer.emitSpeech(
      const LocalSpeechEvent(
        source: 'remote',
        utteranceId: 'remote-utt-1',
        text: '엄마 오늘 점심 식사 맛있게 드셨어요?',
        isPartial: false,
      ),
    );
    await analyzer.emitSpeech(
      const LocalSpeechEvent(
        source: 'local',
        utteranceId: 'local-utt-1',
        text: '응 잘 먹었어',
        isPartial: false,
      ),
    );
    await settle(tester);

    expect(find.text('엄마 오늘 점심 식사 맛있게 드셨어요?'), findsOneWidget);
    expect(find.text('응 잘 먹었어'), findsNothing);
    expect(repo.inspectedTranscripts, hasLength(2));
    expect(repo.inspectedTranscripts.first['speaker'], 'remote');
    expect(repo.inspectedTranscripts.last['speaker'], 'local');
    expect(find.text('사기 전화일 수\n있어요!'), findsNothing);

    // 2. 위험 발화 시 전체 통화 내역이 서버 1·2차 AI+RAG로 전달되고 danger 판정 시 즉시 경고를 띄웁니다.
    await analyzer.emitSpeech(
      const LocalSpeechEvent(
        source: 'remote',
        utteranceId: 'remote-utt-2',
        text: '여기는 금융감독원입니다. 지금 당장 적금을 해지하고 안전계좌로 이체하세요.',
        isPartial: true,
      ),
    );
    await settle(tester);

    expect(repo.inspectedTranscripts, hasLength(3));
    final inspected = repo.inspectedTranscripts.last;
    expect(inspected['call_id'], callId);
    expect(inspected['emit_caption'], isFalse);
    expect(inspected['is_partial'], isTrue);
    expect(inspected['matched_keywords'], containsAll(['금융감독원', '적금', '안전계좌']));
    expect(
      inspected['conversation'],
      containsAllInOrder([
        '상대방: 엄마 오늘 점심 식사 맛있게 드셨어요?',
        '나: 응 잘 먹었어',
        '상대방: 여기는 금융감독원입니다. 지금 당장 적금을 해지하고 안전계좌로 이체하세요.',
      ]),
    );
    expect(find.text('사기 전화일 수\n있어요!'), findsOneWidget);
    expect(find.text('통화 끊기'), findsWidgets);
  });

  testWidgets('CallSheet in externalPhone/counterpart mode shows live captions without phishing warnings or server inspection', (tester) async {
    final analyzer = NoopCallVoiceAnalyzer(enableInspection: false);
    final (repo, family, _) = await pumpCallWidget(
      tester,
      CallSheet(
        localParticipantId: 'counterpart',
        callerId: 'counterpart',
        calleeId: 'senior',
        peerName: '어머니 김순자',
        peerPhone: '02-0000-1332',
        rtcSession: NoopRtcPeerSession(),
        voiceAnalyzer: analyzer,
      ),
    );
    await settle(tester);
    final callId = family.state.data.activeCall!.id;
    await family.answerCall(callId);
    await settle(tester);

    expect(analyzer.started, isTrue);
    expect(find.text('외부 통화'), findsOneWidget);
    expect(find.text('핑거벨이 통화를 확인하고 있어요'), findsNothing);
    expect(find.text('실시간 자막'), findsOneWidget);

    await analyzer.emitSpeech(
      const LocalSpeechEvent(
        source: 'remote',
        utteranceId: 'remote-utt-1',
        text: '금융감독원 적금 해지하라고 하셨나요?',
        isPartial: false,
      ),
    );
    await settle(tester);

    expect(find.text('금융감독원 적금 해지하라고 하셨나요?'), findsOneWidget);
    expect(repo.inspectedTranscripts, isEmpty);
    expect(find.text('사기 전화일 수\n있어요!'), findsNothing);
  });
}
