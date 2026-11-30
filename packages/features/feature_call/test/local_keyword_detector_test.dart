import 'dart:convert';
import 'dart:typed_data';

import 'package:feature_call/feature_call.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  group('CallKeywordDetector', () {
    test('detects Korean phishing trigger keywords regardless of spacing', () {
      expect(
        CallKeywordDetector.detect('여기는 금융 감독원 민원실 김철수 조사관입니다.'),
        containsAll(['금융감독원', '민원실', '조사관']),
      );
      expect(
        CallKeywordDetector.detect('노후 적금을 만기 전 해지하시고 안전 계좌로 전액 이체하세요'),
        containsAll(['적금', '만기전', '해지', '안전계좌', '전액이체']),
      );
      expect(
        CallKeywordDetector.detect('수사 기밀이니 가족에게는 절대 비밀로 하세요'),
        containsAll(['수사기밀', '비밀로']),
      );
      expect(
        CallKeywordDetector.detect('팀뷰어 원격 제어 앱을 설치해 주세요'),
        containsAll(['팀뷰어', '원격제어', '앱을설치']),
      );
    });

    test('returns empty list for normal everyday family conversations', () {
      const normals = [
        '엄마 오늘 점심 식사는 맛있게 챙겨 드셨어요?',
        '이번 주말에 민준이랑 좋아하는 반찬 가지고 집에 들를게요.',
        '날씨가 쌀쌀하니까 외출하실 때 따뜻한 옷 챙겨 입으세요.',
        '병원 예약 시간이 내일 오전 열 시 맞죠?',
      ];
      for (final line in normals) {
        expect(CallKeywordDetector.detect(line), isEmpty, reason: 'False positive on: $line');
      }
    });
  });

  group('LocalConversationBuffer & LocalInspectionGate', () {
    test('forwards every word/utterance update (even without static keywords) for Stage 1 AI+RAG screening', () {
      final gate = LocalInspectionGate();

      // 1. 고정 키워드가 전혀 없는 일반·신종 발화도 매 단어 변화마다 1차 AI+RAG 스크리닝으로 전달됩니다.
      final p1 = gate.evaluate(
        speaker: 'remote',
        utteranceId: 'remote-utt-1',
        text: '엄마 오늘',
        isPartial: true,
      );
      expect(p1, isNotNull);
      expect(p1!.isPartial, isTrue);
      expect(p1.matchedKeywords, isEmpty);
      expect(p1.conversation, ['상대방: 엄마 오늘']);

      // 동일한 부분 텍스트 반복은 중복 전송을 생략합니다.
      final p1Dup = gate.evaluate(
        speaker: 'remote',
        utteranceId: 'remote-utt-1',
        text: '엄마 오늘',
        isPartial: true,
      );
      expect(p1Dup, isNull);

      // 새 단어가 붙으면 즉시 다시 1차 AI+RAG로 전달됩니다.
      final p2 = gate.evaluate(
        speaker: 'remote',
        utteranceId: 'remote-utt-1',
        text: '엄마 오늘 점심 맛있게 드셨어요?',
        isPartial: true,
      );
      expect(p2, isNotNull);
      expect(p2!.conversation, ['상대방: 엄마 오늘 점심 맛있게 드셨어요?']);

      // 직전 부분 발화와 완전히 동일한 확정 발화는 중복 호출을 생략하고 버퍼에만 확정 반영합니다.
      final f1Dup = gate.evaluate(
        speaker: 'remote',
        utteranceId: 'remote-utt-1',
        text: '엄마 오늘 점심 맛있게 드셨어요?',
        isPartial: false,
      );
      expect(f1Dup, isNull);

      // 내 응답 확정 발화도 전체 대화 맥락과 함께 전달됩니다.
      final f2 = gate.evaluate(
        speaker: 'local',
        utteranceId: 'local-utt-1',
        text: '응 잘 먹었어',
        isPartial: false,
      );
      expect(f2, isNotNull);
      expect(f2!.isPartial, isFalse);
      expect(f2.conversation, [
        '상대방: 엄마 오늘 점심 맛있게 드셨어요?',
        '나: 응 잘 먹었어',
      ]);
    });

    test('retains full multi-turn call history beyond 8 turns and wipes RAM on clear', () {
      final gate = LocalInspectionGate();

      for (var i = 1; i <= 15; i++) {
        final req = gate.evaluate(
          speaker: i.isOdd ? 'remote' : 'local',
          utteranceId: 'utt-$i',
          text: '대화 내용 $i번째 문장입니다',
          isPartial: false,
        );
        expect(req, isNotNull);
      }

      // 기존 8턴 제한 없이 전체 통화 내역이 모두 유지되어 2단계 메인 AI로 전달됩니다.
      final latest = gate.evaluate(
        speaker: 'remote',
        utteranceId: 'utt-16',
        text: '여기는 금융감독원인데 대포통장이 개설됐어요',
        isPartial: true,
      );
      expect(latest, isNotNull);
      expect(latest!.matchedKeywords, containsAll(['금융감독원', '대포통장']));
      expect(latest.conversation, hasLength(16));
      expect(latest.conversation.first, '상대방: 대화 내용 1번째 문장입니다');
      expect(latest.conversation.last, '상대방: 여기는 금융감독원인데 대포통장이 개설됐어요');

      // clear() 호출 시 통화 전체 내역 버퍼를 즉시 메모리에서 삭제합니다.
      gate.clear();
      expect(gate.buffer.snapshot(), isEmpty);
    });
  });

  group('cleanLocalSttText & WhisperApiClient', () {
    test('strips Whisper hallucinations, SentencePiece prefix, metadata tags, and noise', () {
      expect(cleanLocalSttText('▁여기는 금융감독원입니다. '), '여기는 금융감독원입니다.');
      expect(cleanLocalSenseVoiceText('<|ko|><|NEUTRAL|> 여기는 금융감독원입니다. '), '여기는 금융감독원입니다.');
      expect(cleanWhisperTranscript('MBC 뉴스 이덕영입니다.'), '');
      expect(cleanWhisperTranscript('시청해주셔서 감사합니다.'), '');
      expect(cleanWhisperTranscript('구독과 좋아요 부탁드립니다'), '');
      expect(cleanWhisperTranscript('[음악]'), '');
      expect(cleanWhisperTranscript('Thank you for watching.'), '');
      expect(cleanLocalSttText('어'), '');
    });

    test('encodePcm16ToWav writes valid RIFF/WAVE header', () {
      final pcm = Uint8List(320);
      final wav = encodePcm16ToWav(pcm);
      expect(wav.length, 44 + 320);
      expect(ascii.decode(wav.sublist(0, 4)), 'RIFF');
      expect(ascii.decode(wav.sublist(8, 12)), 'WAVE');
      expect(ascii.decode(wav.sublist(36, 40)), 'data');
    });

    test('WhisperApiClient sends OpenRouter JSON payload and handles HTTP failures gracefully', () async {
      Map<String, dynamic>? capturedBody;
      String? capturedAuth;
      final mockClient = MockClient((req) async {
        capturedAuth = req.headers['Authorization'];
        capturedBody = jsonDecode(req.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({'text': ' 여기는 금융감독원 김철수 조사관입니다. '}),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });

      final client = WhisperApiClient(
        const WhisperApiConfig(
          endpoint: 'https://openrouter.ai/api/v1/audio/transcriptions',
          apiKey: 'test-key-123',
          model: 'openai/whisper-large-v3-turbo',
          provider: 'openrouter',
        ),
        client: mockClient,
      );
      final text = await client.transcribePcm16(
        Uint8List(640),
        prompt: '이전 문맥',
      );
      expect(text, '여기는 금융감독원 김철수 조사관입니다.');
      expect(capturedAuth, 'Bearer test-key-123');
      expect(capturedBody?['model'], 'openai/whisper-large-v3-turbo');
      expect(capturedBody?['language'], 'ko');
      expect(capturedBody?['prompt'], '이전 문맥');
      expect((capturedBody?['input_audio'] as Map)['format'], 'wav');

      final failing = WhisperApiClient(
        const WhisperApiConfig(
          endpoint: 'https://openrouter.ai/api/v1/audio/transcriptions',
          apiKey: 'test-key-123',
        ),
        client: MockClient((_) async => http.Response('err', 500)),
      );
      final failRes = await failing.transcribePcm16Result(Uint8List(640));
      expect(failRes.ok, isFalse);
      expect(failRes.text, '');

      final okRes = await client.transcribePcm16Result(Uint8List(640));
      expect(okRes.ok, isTrue);
      expect(okRes.text, '여기는 금융감독원 김철수 조사관입니다.');
    });
  });
}
