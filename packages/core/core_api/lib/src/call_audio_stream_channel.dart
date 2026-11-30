import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:web_socket_channel/web_socket_channel.dart';

import 'realtime_channel.dart';

/// 통화 중 16kHz PCM16LE 음성을 서버(`/api/v1/calls/{id}/audio/stream`)로 실시간 스트리밍하는 WebSocket 채널.
///
/// 연결이 잠시 끊겨도 통화를 방해하지 않고 짧은 간격으로 다시 연결하며,
/// 오프라인 동안 쌓인 오래된 음성은 버려 실시간 지연을 유지합니다.
class CallAudioStreamChannel {
  final Uri uri;
  final SocketConnector _connect;
  final Duration pingInterval;

  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _sub;
  Timer? _retry;
  Timer? _ping;
  int _attempt = 0;
  bool _connected = false;
  bool _muted = false;
  bool _disposed = false;
  bool _terminal = false;

  CallAudioStreamChannel(
    this.uri, {
    SocketConnector? connector,
    this.pingInterval = const Duration(seconds: 10),
  }) : _connect = connector ?? WebSocketChannel.connect;

  bool get isConnected => _connected && !_disposed && !_terminal;
  bool get isTerminal => _terminal;

  void connect() {
    if (_disposed || _terminal || _channel != null) return;
    _retry?.cancel();
    final WebSocketChannel channel;
    try {
      channel = _connect(uri);
    } catch (_) {
      _scheduleRetry();
      return;
    }
    _channel = channel;
    channel.ready.then((_) {
      if (_channel != channel || _disposed || _terminal) return;
      _attempt = 0;
      _connected = true;
      if (_muted) {
        _safeSendJson({'type': 'mute', 'muted': true});
      }
      _ping?.cancel();
      _ping = Timer.periodic(pingInterval, (_) => _safeSendText('ping'));
    }, onError: (_) => _drop(channel));

    _sub = channel.stream.listen(
      (data) {
        if (data is! String) return;
        try {
          final decoded = jsonDecode(data);
          if (decoded is Map<String, dynamic>) {
            final type = decoded['type'];
            if (type == 'ignored' || type == 'ended' || type == 'error' || type == 'stopped') {
              _terminal = true;
              _connected = false;
              _retry?.cancel();
              _ping?.cancel();
            }
          }
        } on FormatException {
          // 알 수 없는 메시지는 무시합니다.
        }
      },
      onError: (_) => _drop(channel),
      onDone: () => _drop(channel),
      cancelOnError: true,
    );
  }

  /// 원시 PCM16LE 오디오 프레임을 즉시 바이너리 프레임으로 전송합니다.
  /// 연결이 준비되지 않았거나 음소거 상태면 false를 돌려줍니다.
  bool sendPcm(Uint8List pcmBytes) {
    if (!isConnected || _muted || pcmBytes.isEmpty) return false;
    try {
      _channel?.sink.add(pcmBytes);
      return true;
    } catch (_) {
      return false;
    }
  }

  void setMuted(bool muted) {
    if (_muted == muted) return;
    _muted = muted;
    if (isConnected) {
      _safeSendJson({'type': 'mute', 'muted': muted});
    }
  }

  void flush() {
    if (isConnected) {
      _safeSendJson({'type': 'flush'});
    }
  }

  void _safeSendText(String text) {
    try {
      _channel?.sink.add(text);
    } catch (_) {}
  }

  void _safeSendJson(Map<String, dynamic> payload) => _safeSendText(jsonEncode(payload));

  void _drop(WebSocketChannel channel) {
    if (_channel != channel) return;
    _sub?.cancel();
    _sub = null;
    _ping?.cancel();
    _ping = null;
    _channel = null;
    _connected = false;
    if (!_terminal) {
      _scheduleRetry();
    }
  }

  void _scheduleRetry() {
    if (_disposed || _terminal) return;
    _attempt = (_attempt + 1).clamp(1, 6);
    _retry?.cancel();
    _retry = Timer(Duration(milliseconds: 500 * _attempt), connect);
  }

  Future<void> close() async {
    if (_disposed) return;
    _disposed = true;
    _retry?.cancel();
    _retry = null;
    _ping?.cancel();
    _ping = null;
    final channel = _channel;
    _channel = null;
    if (_connected && channel != null) {
      try {
        channel.sink.add(jsonEncode({'type': 'stop'}));
      } catch (_) {}
    }
    _connected = false;
    await _sub?.cancel();
    _sub = null;
    if (channel != null) {
      try {
        await channel.sink.close();
      } catch (_) {}
    }
  }
}
