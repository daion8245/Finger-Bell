import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:core_api/core_api.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'whisper_api_client.dart';

/// 오프라인 대체 로컬 한국어 모델(공식 FunAudioLLM SenseVoice 2024-07-17) 파일 경로.
class LocalFallbackModelPaths {
  final String modelPath;
  final String tokensPath;

  const LocalFallbackModelPaths({
    required this.modelPath,
    required this.tokensPath,
  });
}

/// 로컬 Silero VAD(212 KB) 경로 + 클라이언트 Whisper API 설정 + 선택적 로컬 대체 모델 경로.
class LocalSttRuntimeConfig {
  final String vadPath;
  final WhisperApiConfig? whisper;
  final LocalFallbackModelPaths? fallbackModel;

  const LocalSttRuntimeConfig({
    required this.vadPath,
    this.whisper,
    this.fallbackModel,
  });

  bool get hasApi =>
      whisper != null && whisper!.apiKey.isNotEmpty && whisper!.endpoint.isNotEmpty;

  bool get hasFallbackModel =>
      fallbackModel != null &&
      fallbackModel!.modelPath.isNotEmpty &&
      fallbackModel!.tokensPath.isNotEmpty;

  LocalSttRuntimeConfig copyWith({
    WhisperApiConfig? whisper,
    LocalFallbackModelPaths? fallbackModel,
  }) =>
      LocalSttRuntimeConfig(
        vadPath: vadPath,
        whisper: whisper ?? this.whisper,
        fallbackModel: fallbackModel ?? this.fallbackModel,
      );
}

/// 기기 내부 저장소에 `Silero VAD INT8`(212 KB)과 오프라인 대체 한국어 STT 모델(`SenseVoice 2024-07-17`)을
/// 캐시하고, 백엔드 `/api/v1/stt/client-config`에서 Whisper API 설정을 메모리로만 받아 오는 저장소.
class LocalSttModelStore {
  static const String _vadDirName = 'fingerbell_stt/silero-vad-int8-v5';
  static const String _vadFileName = 'silero_vad.int8.onnx';
  static const String _fallbackDirName = 'fingerbell_stt/sense-voice-int8-2024-07-17';
  static const List<String> _fallbackFiles = <String>['model.int8.onnx', 'tokens.txt'];
  static const List<String> _legacyModelDirs = <String>[
    'fingerbell_stt/sense-voice-int8-2025-09-09',
    'fingerbell_stt/moonshine-tiny-ko-2026-02-27',
  ];

  static final LocalSttModelStore instance = LocalSttModelStore._();
  LocalSttModelStore._();

  Future<LocalSttRuntimeConfig>? _inFlight;
  Future<LocalFallbackModelPaths?>? _fallbackInFlight;
  LocalSttRuntimeConfig? _cached;
  LocalFallbackModelPaths? _cachedFallback;
  String? _lastStatus;
  final Set<void Function(String)> _statusListeners = <void Function(String)>{};
  String? _lastFallbackStatus;
  final Set<void Function(String)> _fallbackStatusListeners = <void Function(String)>{};

  bool get isReady => _cached != null;

  void _emitStatus(String status) {
    _lastStatus = status;
    for (final listener in List<void Function(String)>.of(_statusListeners)) {
      listener(status);
    }
  }

  void _emitFallbackStatus(String status) {
    _lastFallbackStatus = status;
    for (final listener in List<void Function(String)>.of(_fallbackStatusListeners)) {
      listener(status);
    }
  }

  /// 로컬 VAD(212 KB) + Whisper API 설정(+ 로컬 대체 모델 경로 확인)을 빠르게 준비합니다.
  ///
  /// API 키가 있으면 212 KB VAD만 확인하고 즉시 반환한 뒤, 오프라인 대체 모델은 백그라운드에서 조용히 캐시합니다.
  Future<LocalSttRuntimeConfig> ensureReady(
    ApiConfig apiConfig, {
    void Function(String status)? onStatus,
  }) {
    final ready = _cached;
    if (ready != null && File(ready.vadPath).existsSync() && (ready.hasApi || ready.hasFallbackModel)) {
      final latestFallback = _cachedFallback;
      final merged = (latestFallback != null && !ready.hasFallbackModel)
          ? ready.copyWith(fallbackModel: latestFallback)
          : ready;
      _cached = merged;
      if (!merged.hasFallbackModel) {
        unawaited(ensureFallbackModelReady(apiConfig).catchError((Object _) => null));
      }
      return Future.value(merged);
    }
    if (onStatus != null) {
      _statusListeners.add(onStatus);
      final current = _lastStatus;
      if (current != null) onStatus(current);
    }
    final future = _inFlight ??= _prepare(apiConfig).whenComplete(() {
      _inFlight = null;
      _lastStatus = null;
      _statusListeners.clear();
    });
    if (onStatus == null) return future;
    return future.whenComplete(() => _statusListeners.remove(onStatus));
  }

  /// API 실패·오프라인 시 사용할 공식 한국어 로컬 모델(`SenseVoice 2024-07-17`)을 1회 받아 캐시합니다.
  Future<LocalFallbackModelPaths?> ensureFallbackModelReady(
    ApiConfig apiConfig, {
    void Function(String status)? onStatus,
  }) {
    final existing = _cachedFallback;
    if (existing != null && _fallbackExists(existing)) {
      return Future.value(existing);
    }
    if (onStatus != null) {
      _fallbackStatusListeners.add(onStatus);
      final current = _lastFallbackStatus;
      if (current != null) onStatus(current);
    }
    final future = _fallbackInFlight ??=
        _prepareFallbackModel(apiConfig, onStatus: _emitFallbackStatus).whenComplete(() {
      _fallbackInFlight = null;
      _lastFallbackStatus = null;
      _fallbackStatusListeners.clear();
    });
    if (onStatus == null) return future;
    return future.whenComplete(() => _fallbackStatusListeners.remove(onStatus));
  }

  static bool _fallbackExists(LocalFallbackModelPaths p) =>
      File(p.modelPath).existsSync() &&
      File(p.modelPath).lengthSync() > 10 * 1024 * 1024 &&
      File(p.tokensPath).existsSync() &&
      File(p.tokensPath).lengthSync() > 1024;

  static void _cleanupLegacyModels(Directory baseDir) {
    for (final rel in _legacyModelDirs) {
      final oldDir = Directory('${baseDir.path}/$rel');
      if (oldDir.existsSync()) {
        try {
          oldDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    }
  }

  Future<LocalSttRuntimeConfig> _prepare(ApiConfig apiConfig) async {
    final baseDir = await getApplicationSupportDirectory();
    _cleanupLegacyModels(baseDir);

    final vadDir = Directory('${baseDir.path}/$_vadDirName');
    await vadDir.create(recursive: true);
    final vadFile = File('${vadDir.path}/$_vadFileName');

    final fbDir = Directory('${baseDir.path}/$_fallbackDirName');
    final candidateFb = LocalFallbackModelPaths(
      modelPath: '${fbDir.path}/model.int8.onnx',
      tokensPath: '${fbDir.path}/tokens.txt',
    );
    if (_fallbackExists(candidateFb)) {
      _cachedFallback = candidateFb;
    }

    _emitStatus('음성 인식 준비 중…');
    final client = http.Client();
    WhisperApiConfig? whisperConfig;
    var serverHasFallback = false;
    try {
      // 1. 로컬 Silero VAD(212 KB) 캐시 확인/다운로드
      if (!vadFile.existsSync() || vadFile.lengthSync() < 50 * 1024) {
        final fileUri = apiConfig.endpoint('/stt/models/files/$_vadFileName');
        final fileResp = await client.get(fileUri).timeout(const Duration(seconds: 15));
        if (fileResp.statusCode != 200 || fileResp.bodyBytes.length < 50 * 1024) {
          throw StateError('VAD 모델 다운로드 실패 (${fileResp.statusCode})');
        }
        final part = File('${vadDir.path}/$_vadFileName.part');
        await part.writeAsBytes(fileResp.bodyBytes, flush: true);
        if (vadFile.existsSync()) vadFile.deleteSync();
        part.renameSync(vadFile.path);
      }

      // 2. 백엔드 런타임 Whisper API 설정 조회(오프라인이어도 로컬 캐시가 있으면 계속 진행)
      try {
        final cfgUri = apiConfig.endpoint('/stt/client-config');
        final cfgResp = await client.get(cfgUri).timeout(const Duration(seconds: 8));
        if (cfgResp.statusCode == 200) {
          final cfgJson = jsonDecode(utf8.decode(cfgResp.bodyBytes));
          if (cfgJson is Map<String, dynamic>) {
            serverHasFallback = cfgJson['fallback_ready'] == true;
            final apiKey = (cfgJson['api_key'] as String? ?? '').trim();
            final endpoint = (cfgJson['endpoint'] as String? ?? '').trim();
            if (apiKey.isNotEmpty && endpoint.isNotEmpty) {
              whisperConfig = WhisperApiConfig(
                endpoint: endpoint,
                apiKey: apiKey,
                model: (cfgJson['model'] as String? ?? 'gpt-live-transcribe').trim(),
                language: (cfgJson['language'] as String? ?? 'ko').trim(),
                provider: (cfgJson['provider'] as String? ?? 'openai_realtime').trim(),
              );
            }
          }
        }
      } catch (e) {
        debugPrint('[LocalSttModelStore] client-config fetch failed: ${e.runtimeType}');
      }
    } finally {
      client.close();
    }

    if (!vadFile.existsSync()) {
      throw StateError('로컬 VAD 모델 파일이 준비되지 않았어요.');
    }

    var fallback = _cachedFallback;
    if (whisperConfig == null && fallback == null) {
      // API 키가 없거나 백엔드 설정을 못 받았으면 로컬 대체 모델을 즉시 받아 오프라인 모드로 구동합니다.
      fallback = await ensureFallbackModelReady(apiConfig, onStatus: _emitStatus);
    } else if (fallback == null && serverHasFallback) {
      // API를 쓸 수 있을 때는 통화를 막지 않고 백그라운드에서 대체 모델을 미리 받아 둡니다.
      unawaited(ensureFallbackModelReady(apiConfig).catchError((Object _) => null));
    }

    if (whisperConfig == null && fallback == null) {
      throw StateError('음성인식 API와 로컬 대체 모델이 모두 준비되지 않았어요.');
    }

    final runtime = LocalSttRuntimeConfig(
      vadPath: vadFile.path,
      whisper: whisperConfig,
      fallbackModel: fallback,
    );
    _cached = runtime;
    return runtime;
  }

  Future<LocalFallbackModelPaths?> _prepareFallbackModel(
    ApiConfig apiConfig, {
    void Function(String status)? onStatus,
  }) async {
    final baseDir = await getApplicationSupportDirectory();
    final dir = Directory('${baseDir.path}/$_fallbackDirName');
    await dir.create(recursive: true);

    final paths = LocalFallbackModelPaths(
      modelPath: '${dir.path}/model.int8.onnx',
      tokensPath: '${dir.path}/tokens.txt',
    );
    if (_fallbackExists(paths)) {
      _cachedFallback = paths;
      final cur = _cached;
      if (cur != null) _cached = cur.copyWith(fallbackModel: paths);
      return paths;
    }

    onStatus?.call('오프라인 대체 음성 모델 준비 중…');
    final client = http.Client();
    try {
      final manifestUri = apiConfig.endpoint('/stt/models/manifest');
      final manifestResp = await client.get(manifestUri).timeout(const Duration(seconds: 15));
      if (manifestResp.statusCode != 200) return null;
      final decoded = jsonDecode(utf8.decode(manifestResp.bodyBytes));
      if (decoded is! Map<String, dynamic> || decoded['fallback_ready'] != true) return null;
      final files = decoded['files'];
      if (files is! List) return null;

      final byName = <String, Map<String, dynamic>>{};
      for (final item in files) {
        if (item is Map<String, dynamic> && item['name'] is String) {
          byName[item['name'] as String] = item;
        }
      }

      var totalBytes = 0;
      for (final name in _fallbackFiles) {
        final meta = byName[name];
        if (meta == null) return null;
        totalBytes += (meta['size'] as num?)?.toInt() ?? 0;
      }

      var downloadedBytes = 0;
      for (final name in _fallbackFiles) {
        final meta = byName[name]!;
        final expectedSize = (meta['size'] as num?)?.toInt() ?? 0;
        final target = File('${dir.path}/$name');
        if (target.existsSync() && expectedSize > 0 && target.lengthSync() == expectedSize) {
          downloadedBytes += expectedSize;
          continue;
        }
        final fileUri = apiConfig.endpoint('/stt/models/files/$name');
        final streamed = await client.send(http.Request('GET', fileUri)).timeout(const Duration(seconds: 30));
        if (streamed.statusCode != 200) return null;

        final part = File('${dir.path}/$name.part');
        final sink = part.openWrite();
        var lastReport = 0;
        try {
          await for (final chunk in streamed.stream) {
            sink.add(chunk);
            downloadedBytes += chunk.length;
            if (totalBytes > 0 && downloadedBytes - lastReport >= 6 * 1024 * 1024) {
              lastReport = downloadedBytes;
              final pct = ((downloadedBytes * 100) ~/ totalBytes).clamp(1, 99);
              onStatus?.call('오프라인 대체 음성 모델 준비 중… $pct%');
            }
          }
          await sink.flush();
        } finally {
          await sink.close();
        }
        if (expectedSize > 0 && part.lengthSync() != expectedSize) {
          try {
            part.deleteSync();
          } catch (_) {}
          return null;
        }
        if (target.existsSync()) target.deleteSync();
        part.renameSync(target.path);
      }

      if (!_fallbackExists(paths)) return null;
      _cachedFallback = paths;
      final cur = _cached;
      if (cur != null) _cached = cur.copyWith(fallbackModel: paths);
      debugPrint('[LocalSttModelStore] Official SenseVoice 2024-07-17 fallback cached');
      return paths;
    } catch (e) {
      debugPrint('[LocalSttModelStore] fallback model download deferred: ${e.runtimeType}');
      return null;
    } finally {
      client.close();
    }
  }
}
