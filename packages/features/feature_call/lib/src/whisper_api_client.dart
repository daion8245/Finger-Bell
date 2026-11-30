import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// 클라이언트 기기에서 직접 호출할 STT API 런타임 설정(메모리 전용, 디스크 미저장).
class WhisperApiConfig {
  final String endpoint;
  final String apiKey;
  final String model;
  final String language;
  final String provider; // 'openai_realtime' | 'openrouter' | 'openai_compat'

  const WhisperApiConfig({
    required this.endpoint,
    required this.apiKey,
    this.model = 'gpt-live-transcribe',
    this.language = 'ko',
    this.provider = 'openai_realtime',
  });

  bool get isOpenRouter =>
      provider == 'openrouter' || endpoint.toLowerCase().contains('openrouter.ai');

  bool get isOpenAiRealtime =>
      !isOpenRouter &&
      (endpoint.toLowerCase().startsWith('ws://') ||
          endpoint.toLowerCase().startsWith('wss://') ||
          model == 'gpt-live-transcribe' ||
          provider == 'openai_realtime');
}

/// Whisper API 호출 결과.
///
/// [ok]가 `false`이면 네트워크 단절·시간 초과·HTTP 오류·키 누락 등 API 호출 자체가 실패한 것이므로
/// 로컬 온디바이스 STT 모델(`SenseVoice 2024-07-17`)로 즉시 자동 대체할 수 있습니다.
class WhisperTranscribeResult {
  final String text;
  final bool ok;

  const WhisperTranscribeResult({required this.text, required this.ok});
}

/// 16kHz 모노 PCM16LE 바이트를 OpenAI Realtime 전용 24kHz 모노 PCM16LE 바이트로 선형 보간 리샘플링합니다.
Uint8List resamplePcm16To24k(Uint8List pcmBytes, {int fromRate = 16000, int toRate = 24000}) {
  final inCount = pcmBytes.length ~/ 2;
  if (inCount == 0 || fromRate == toRate) return pcmBytes;
  final outCount = ((inCount * toRate) / fromRate).round().clamp(1, 1 << 24);
  final src = ByteData.sublistView(pcmBytes, 0, inCount * 2);
  final out = Uint8List(outCount * 2);
  final dst = ByteData.sublistView(out);
  for (var i = 0; i < outCount; i++) {
    final pos = i * (inCount - 1) / (outCount > 1 ? outCount - 1 : 1);
    final idx = pos.floor();
    final frac = pos - idx;
    final s0 = src.getInt16(idx * 2, Endian.little);
    final s1 = idx + 1 < inCount ? src.getInt16((idx + 1) * 2, Endian.little) : s0;
    final sample = (s0 + (s1 - s0) * frac).round().clamp(-32768, 32767);
    dst.setInt16(i * 2, sample, Endian.little);
  }
  return out;
}

/// 16kHz 모노 PCM16LE 바이트에 44바이트 RIFF/WAV 헤더를 붙여 메모리 안에서 바로 WAV로 포장합니다.
Uint8List encodePcm16ToWav(Uint8List pcmBytes, {int sampleRate = 16000, int channels = 1}) {
  final byteRate = sampleRate * channels * 2;
  final blockAlign = channels * 2;
  final dataLen = pcmBytes.length;
  final out = Uint8List(44 + dataLen);
  final hdr = ByteData.sublistView(out, 0, 44);

  out[0] = 0x52;
  out[1] = 0x49;
  out[2] = 0x46;
  out[3] = 0x46;
  hdr.setUint32(4, 36 + dataLen, Endian.little);
  out[8] = 0x57;
  out[9] = 0x41;
  out[10] = 0x56;
  out[11] = 0x45;
  out[12] = 0x66;
  out[13] = 0x6D;
  out[14] = 0x74;
  out[15] = 0x20;
  hdr.setUint32(16, 16, Endian.little);
  hdr.setUint16(20, 1, Endian.little);
  hdr.setUint16(22, channels, Endian.little);
  hdr.setUint32(24, sampleRate, Endian.little);
  hdr.setUint32(28, byteRate, Endian.little);
  hdr.setUint16(32, blockAlign, Endian.little);
  hdr.setUint16(34, 16, Endian.little);
  out[36] = 0x64;
  out[37] = 0x61;
  out[38] = 0x74;
  out[39] = 0x61;
  hdr.setUint32(40, dataLen, Endian.little);
  out.setRange(44, 44 + dataLen, pcmBytes);
  return out;
}

const Set<String> _whisperHallucinationExact = <String>{
  'mbc 뉴스',
  'mbc 뉴스 이덕영입니다',
  'kbs 뉴스',
  'sbs 뉴스',
  '뉴스 이덕영입니다',
  '이덕영입니다',
  '시청해주셔서 감사합니다',
  '시청해 주셔서 감사합니다',
  '영상 시청해주셔서 감사합니다',
  '영상 시청해 주셔서 감사합니다',
  '구독과 좋아요',
  '구독 좋아요',
  '구독과 좋아요 부탁드립니다',
  '구독과 좋아요 알림 설정',
  '영상 편집',
  '자막 제공',
  '자막제공',
  '자막 번역',
  '한글자막',
  '한글 자막',
  '다음 영상에서 만나요',
  '감사합니다',
  '고맙습니다',
  'thank you for watching',
  'thanks for watching',
  'please subscribe',
  'subtitles by',
  'transcribed by',
  'amara.org',
};

const List<String> _whisperHallucinationSubstrings = <String>[
  'mbc 뉴스',
  '시청해주셔서 감사합니다',
  '시청해 주셔서 감사합니다',
  '구독과 좋아요',
  '자막 제공',
  '자막제공',
  '한글자막 by',
  '한글 자막 by',
  'thanks for watching',
  'thank you for watching',
  'subtitles by',
  'amara.org',
];

final RegExp _metaTags = RegExp(r'<\|[^|>]+\|>');
final RegExp _multiSpace = RegExp(r'\s+');
final RegExp _bracketOnly = RegExp(r'^(?:[\[(（【][^\]\)）】]{1,24}[\]\)）】]\s*)+$');
final RegExp _nonSpeechOnly = RegExp(r'^[\s.,?!~…·\-_`"\x27()\[\]♪♫♩♬♥♡★☆ㅋㅎ]+$');
final RegExp _edgeTrimPunct = RegExp(r'^[\s.,?!~…·"\x27`()\[\]]+|[\s.,?!~…·"\x27`()\[\]]+$');

/// Whisper/로컬 STT 전사문에서 무음·잡음 환각, 메타 태그, 의미 없는 기호만 걸러내고 실제 발화는 유지합니다.
String cleanWhisperTranscript(String raw) {
  final stripped = raw
      .replaceAll(_metaTags, ' ')
      .replaceAll('\u2581', ' ')
      .replaceAll(_multiSpace, ' ')
      .trim();
  if (stripped.isEmpty) return '';
  if (_nonSpeechOnly.hasMatch(stripped) || _bracketOnly.hasMatch(stripped)) return '';
  if (stripped.length <= 1) return '';

  final normalized = stripped.toLowerCase().replaceAll(_edgeTrimPunct, '');
  if (normalized.isEmpty) return '';
  if (_whisperHallucinationExact.contains(normalized)) return '';
  if (normalized.length <= 44 && _whisperHallucinationSubstrings.any(normalized.contains)) {
    return '';
  }
  return stripped;
}

/// 클라이언트 기기에서 OpenAI Realtime(`gpt-live-transcribe`), OpenRouter, 또는 OpenAI 호환 STT API를
/// Keep-Alive 영구 연결로 직접 호출하는 경량 클라이언트.
class WhisperApiClient {
  final WhisperApiConfig config;
  final http.Client _client;
  final bool _ownsClient;
  bool _closed = false;

  WebSocket? _ws;
  StreamIterator<dynamic>? _wsEvents;
  bool _wsSessionReady = false;
  Future<void> _wsSerial = Future<void>.value();

  WhisperApiClient(this.config, {http.Client? client})
      : _client = client ?? http.Client(),
        _ownsClient = client == null;

  Future<String> transcribePcm16(
    Uint8List pcmBytes, {
    String? prompt,
    Duration timeout = const Duration(seconds: 6),
  }) async {
    final res = await transcribePcm16Result(pcmBytes, prompt: prompt, timeout: timeout);
    return res.text;
  }

  /// 16kHz 모노 PCM16LE 구간을 STT API로 전사합니다.
  ///
  /// 호출 성공 여부([WhisperTranscribeResult.ok])를 함께 돌려줘,
  /// 실패 시 호출부가 로컬 온디바이스 STT 모델로 즉시 전환할 수 있게 합니다.
  Future<WhisperTranscribeResult> transcribePcm16Result(
    Uint8List pcmBytes, {
    String? prompt,
    Duration timeout = const Duration(seconds: 6),
  }) async {
    if (_closed || pcmBytes.isEmpty) {
      return const WhisperTranscribeResult(text: '', ok: true);
    }
    if (config.apiKey.isEmpty || config.endpoint.isEmpty) {
      return const WhisperTranscribeResult(text: '', ok: false);
    }
    if (config.isOpenAiRealtime) {
      return _enqueueRealtime(() => _transcribeRealtime(pcmBytes, prompt: prompt, timeout: timeout));
    }
    final wavBytes = encodePcm16ToWav(pcmBytes);
    final uri = Uri.parse(config.endpoint);
    final cleanPrompt = (prompt ?? '').trim();

    try {
      final http.Response resp;
      if (config.isOpenRouter) {
        final body = <String, Object>{
          'model': config.model,
          'input_audio': <String, Object>{
            'data': base64Encode(wavBytes),
            'format': 'wav',
          },
          'language': config.language,
          'temperature': 0,
          if (cleanPrompt.isNotEmpty) 'prompt': cleanPrompt,
        };
        resp = await _client
            .post(
              uri,
              headers: <String, String>{
                'Authorization': 'Bearer ${config.apiKey}',
                'Content-Type': 'application/json',
                'HTTP-Referer': 'https://fingerbell.local',
                'X-Title': 'FingerBell',
              },
              body: jsonEncode(body),
            )
            .timeout(timeout);
      } else {
        final req = http.MultipartRequest('POST', uri)
          ..headers['Authorization'] = 'Bearer ${config.apiKey}'
          ..fields['model'] = config.model
          ..fields['language'] = config.language
          ..fields['temperature'] = '0';
        if (cleanPrompt.isNotEmpty) {
          req.fields['prompt'] = cleanPrompt;
        }
        req.files.add(
          http.MultipartFile.fromBytes(
            'file',
            wavBytes,
            filename: 'utterance.wav',
          ),
        );
        final streamed = await _client.send(req).timeout(timeout);
        resp = await http.Response.fromStream(streamed).timeout(timeout);
      }

      if (resp.statusCode != 200) {
        debugPrint('[WhisperApiClient] HTTP ${resp.statusCode}');
        return const WhisperTranscribeResult(text: '', ok: false);
      }
      final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      if (decoded is! Map<String, dynamic>) {
        return const WhisperTranscribeResult(text: '', ok: false);
      }
      final text = decoded['text'];
      if (text is! String) {
        return const WhisperTranscribeResult(text: '', ok: false);
      }
      return WhisperTranscribeResult(text: cleanWhisperTranscript(text), ok: true);
    } on TimeoutException {
      debugPrint('[WhisperApiClient] timeout');
      return const WhisperTranscribeResult(text: '', ok: false);
    } catch (e) {
      debugPrint('[WhisperApiClient] error: ${e.runtimeType}');
      return const WhisperTranscribeResult(text: '', ok: false);
    }
  }

  Future<T> _enqueueRealtime<T>(Future<T> Function() fn) {
    final completer = Completer<T>();
    _wsSerial = _wsSerial.then((_) async {
      try {
        completer.complete(await fn());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  Map<String, Object?> _buildSessionUpdatePayload({String? prompt}) {
    final cleanPrompt = (prompt ?? '').trim();
    return <String, Object?>{
      'type': 'session.update',
      'session': <String, Object?>{
        'type': 'transcription',
        'audio': <String, Object?>{
          'input': <String, Object?>{
            'format': <String, Object?>{
              'type': 'audio/pcm',
              'rate': 24000,
            },
            'transcription': <String, Object?>{
              'model': config.model,
              'languages': <String>[config.language],
              if (cleanPrompt.isNotEmpty) 'prompt': cleanPrompt,
            },
            'turn_detection': null,
          },
        },
      },
    };
  }

  Future<Map<String, dynamic>?> _nextWsEvent(Duration remaining) async {
    final it = _wsEvents;
    if (it == null) return null;
    final hasNext = await it.moveNext().timeout(remaining);
    if (!hasNext) return null;
    final raw = it.current;
    if (raw is! String) return null;
    final decoded = jsonDecode(raw);
    return decoded is Map<String, dynamic> ? decoded : null;
  }

  Future<void> _ensureRealtimeSession(DateTime deadline) async {
    if (_ws != null && _wsEvents != null && _wsSessionReady) return;
    await _closeRealtimeSocket();
    final remaining = deadline.difference(DateTime.now());
    if (remaining <= Duration.zero) {
      throw TimeoutException('realtime connect timeout');
    }
    final ws = await WebSocket.connect(
      config.endpoint,
      headers: <String, dynamic>{'Authorization': 'Bearer ${config.apiKey}'},
    ).timeout(remaining);
    _ws = ws;
    _wsEvents = StreamIterator<dynamic>(ws);

    ws.add(jsonEncode(_buildSessionUpdatePayload()));
    while (true) {
      final rem = deadline.difference(DateTime.now());
      if (rem <= Duration.zero) throw TimeoutException('session.updated timeout');
      final ev = await _nextWsEvent(rem);
      if (ev == null) throw StateError('realtime socket closed');
      final type = ev['type'];
      if (type == 'session.updated') {
        _wsSessionReady = true;
        return;
      }
      if (type == 'error') {
        throw StateError('realtime session.update error');
      }
    }
  }

  Future<WhisperTranscribeResult> _transcribeRealtime(
    Uint8List pcmBytes, {
    String? prompt,
    required Duration timeout,
  }) async {
    final effectiveTimeout =
        timeout < const Duration(seconds: 8) ? const Duration(seconds: 8) : timeout;
    final deadline = DateTime.now().add(effectiveTimeout);
    try {
      await _ensureRealtimeSession(deadline);
      final ws = _ws!;
      final pcm24k = resamplePcm16To24k(pcmBytes);
      const chunkBytes = 19200; // 400ms @ 24kHz 16-bit mono
      for (var offset = 0; offset < pcm24k.length; offset += chunkBytes) {
        final end =
            (offset + chunkBytes < pcm24k.length) ? offset + chunkBytes : pcm24k.length;
        ws.add(jsonEncode(<String, Object>{
          'type': 'input_audio_buffer.append',
          'audio': base64Encode(Uint8List.sublistView(pcm24k, offset, end)),
        }));
      }
      ws.add(jsonEncode(const <String, Object>{'type': 'input_audio_buffer.commit'}));

      String? committedItemId;
      while (true) {
        final rem = deadline.difference(DateTime.now());
        if (rem <= Duration.zero) throw TimeoutException('realtime transcribe timeout');
        final ev = await _nextWsEvent(rem);
        if (ev == null) throw StateError('realtime socket closed');
        final type = ev['type'];
        if (type == 'input_audio_buffer.committed') {
          committedItemId = ev['item_id'] as String?;
        } else if (type == 'conversation.item.input_audio_transcription.completed') {
          final itemId = ev['item_id'] as String?;
          if (committedItemId == null || itemId == committedItemId) {
            final transcript = ev['transcript'] as String? ?? '';
            return WhisperTranscribeResult(
              text: cleanWhisperTranscript(transcript),
              ok: true,
            );
          }
        } else if (type == 'conversation.item.input_audio_transcription.failed') {
          final itemId = ev['item_id'] as String?;
          if (committedItemId == null || itemId == committedItemId) {
            throw StateError('realtime transcription failed');
          }
        } else if (type == 'error') {
          throw StateError('realtime error');
        }
      }
    } on TimeoutException {
      debugPrint('[WhisperApiClient] realtime timeout');
      await _closeRealtimeSocket();
      return const WhisperTranscribeResult(text: '', ok: false);
    } catch (e) {
      debugPrint('[WhisperApiClient] realtime error: ${e.runtimeType}');
      await _closeRealtimeSocket();
      return const WhisperTranscribeResult(text: '', ok: false);
    }
  }

  Future<void> _closeRealtimeSocket() async {
    _wsSessionReady = false;
    final it = _wsEvents;
    _wsEvents = null;
    final ws = _ws;
    _ws = null;
    try {
      await it?.cancel();
    } catch (_) {}
    try {
      await ws?.close();
    } catch (_) {}
  }

  void close() {
    if (_closed) return;
    _closed = true;
    unawaited(_closeRealtimeSocket());
    if (_ownsClient) {
      _client.close();
    }
  }
}
