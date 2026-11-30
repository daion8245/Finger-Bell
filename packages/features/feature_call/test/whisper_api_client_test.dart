import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:feature_call/src/whisper_api_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('resamplePcm16To24k converts 16kHz PCM16LE to 24kHz PCM16LE', () {
    const inSamples = 1600;
    final src = Uint8List(inSamples * 2);
    final bd = ByteData.sublistView(src);
    for (var i = 0; i < inSamples; i++) {
      bd.setInt16(i * 2, (i % 100) * 50, Endian.little);
    }

    final out = resamplePcm16To24k(src);
    expect(out.length, 2400 * 2);
  });

  test('WhisperApiClient streams audio to OpenAI Realtime WebSocket and returns transcript', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final receivedTypes = <String>[];
    String? authHeader;

    server.listen((HttpRequest req) async {
      authHeader = req.headers.value('authorization');
      final ws = await WebSocketTransformer.upgrade(req);
      await for (final raw in ws) {
        final msg = jsonDecode(raw as String) as Map<String, dynamic>;
        final type = msg['type'] as String;
        receivedTypes.add(type);
        if (type == 'session.update') {
          final session = msg['session'] as Map<String, dynamic>;
          final audio = session['audio'] as Map<String, dynamic>;
          final input = audio['input'] as Map<String, dynamic>;
          final tx = input['transcription'] as Map<String, dynamic>;
          expect(tx['model'], 'gpt-live-transcribe');
          expect(input['format'], {'type': 'audio/pcm', 'rate': 24000});
          expect(input['turn_detection'], isNull);
          ws.add(jsonEncode({'type': 'session.updated'}));
        } else if (type == 'input_audio_buffer.commit') {
          ws.add(jsonEncode({'type': 'input_audio_buffer.committed', 'item_id': 'item_1'}));
          ws.add(jsonEncode({
            'type': 'conversation.item.input_audio_transcription.completed',
            'item_id': 'item_1',
            'transcript': '계좌 이체 부탁드립니다',
          }));
        }
      }
    });

    final client = WhisperApiClient(
      WhisperApiConfig(
        endpoint: 'ws://127.0.0.1:${server.port}/v1/realtime?intent=transcription',
        apiKey: 'sk-proj-test',
        model: 'gpt-live-transcribe',
        provider: 'openai_realtime',
      ),
    );

    try {
      final pcm = Uint8List(3200);
      final res = await client.transcribePcm16Result(pcm);
      expect(res.ok, isTrue);
      expect(res.text, '계좌 이체 부탁드립니다');
      expect(authHeader, 'Bearer sk-proj-test');
      expect(receivedTypes, containsAllInOrder([
        'session.update',
        'input_audio_buffer.append',
        'input_audio_buffer.commit',
      ]));
    } finally {
      client.close();
      await server.close(force: true);
    }
  });
}
