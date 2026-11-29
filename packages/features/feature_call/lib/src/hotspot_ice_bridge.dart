import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

typedef CandidateInjector = Future<void> Function(String candidate, String? sdpMid, int? sdpMLineIndex);

/// Parsed subset of an SDP ICE candidate attribute line.
class ParsedIceCandidate {
  final String foundation;
  final String component;
  final String protocol;
  final String priority;
  final String address;
  final int port;
  final String type;
  final String? ufrag;

  const ParsedIceCandidate({
    required this.foundation,
    required this.component,
    required this.protocol,
    required this.priority,
    required this.address,
    required this.port,
    required this.type,
    this.ufrag,
  });

  static ParsedIceCandidate? tryParse(String raw) {
    final trimmed = raw.trim().replaceFirst(RegExp(r'^a='), '');
    final parts = trimmed.split(RegExp(r'\s+'));
    if (parts.length < 8) return null;
    if (!parts[0].startsWith('candidate:')) return null;
    if (parts[6].toLowerCase() != 'typ') return null;
    final port = int.tryParse(parts[5]);
    if (port == null || port <= 0) return null;
    String? ufrag;
    for (var i = 8; i + 1 < parts.length; i += 2) {
      if (parts[i] == 'ufrag') {
        ufrag = parts[i + 1];
        break;
      }
    }
    return ParsedIceCandidate(
      foundation: parts[0],
      component: parts[1],
      protocol: parts[2].toLowerCase(),
      priority: parts[3],
      address: parts[4],
      port: port,
      type: parts[7].toLowerCase(),
      ufrag: ufrag,
    );
  }
}

bool isPrivateLanIpv4(String ip) {
  final parts = ip.split('.');
  if (parts.length != 4) return false;
  final a = int.tryParse(parts[0]);
  final b = int.tryParse(parts[1]);
  final c = int.tryParse(parts[2]);
  final d = int.tryParse(parts[3]);
  if (a == null || b == null || c == null || d == null) return false;
  if (a < 0 || a > 255 || b < 0 || b > 255 || c < 0 || c > 255 || d < 0 || d > 255) {
    return false;
  }
  if (a == 10) return true;
  if (a == 172 && b >= 16 && b <= 31) return true;
  if (a == 192 && b == 168) return true;
  return false;
}

/// Finds the device's local hotspot/tethering IPv4 address (e.g. `swlan0` on Samsung)
/// which Android's `ConnectivityManager` omits from WebRTC's `NetworkMonitor`.
Future<String?> detectHotspotIpv4({
  Future<List<NetworkInterface>> Function()? listInterfaces,
}) async {
  final getter = listInterfaces ??
      () => NetworkInterface.list(type: InternetAddressType.IPv4, includeLoopback: false);
  final interfaces = await getter();

  bool hasStandardWifi = false;
  String? fallbackCandidate;

  for (final iface in interfaces) {
    final name = iface.name.toLowerCase();
    final privateIp = iface.addresses
        .map((a) => a.address)
        .firstWhere(isPrivateLanIpv4, orElse: () => '');
    if (privateIp.isEmpty) continue;

    if (RegExp(r'^(swlan|ap|softap|rndis|tether|wlan1)').hasMatch(name)) {
      return privateIp;
    }
    if (RegExp(r'^(wlan0|eth|en)').hasMatch(name)) {
      hasStandardWifi = true;
    } else if (!RegExp(r'^(rmnet|ccmni|pdp|v4-|tun|ppp|dummy|lo)').hasMatch(name)) {
      fallbackCandidate ??= privateIp;
    }
  }
  return hasStandardWifi ? null : fallbackCandidate;
}

class _PeerTunnel {
  final InternetAddress remoteAddress;
  final int remotePort;
  final RawDatagramSocket loSocket;
  StreamSubscription<RawSocketEvent>? sub;

  _PeerTunnel({
    required this.remoteAddress,
    required this.remotePort,
    required this.loSocket,
  });

  void close() {
    sub?.cancel();
    loSocket.close();
  }
}

class _ComponentState {
  final String component;
  RawDatagramSocket? extSocket;
  StreamSubscription<RawSocketEvent>? extSub;
  int? activeWebrtcPort;
  final Set<int> knownWebrtcPorts = <int>{};
  final Map<String, _PeerTunnel> tunnels = {};
  final List<(RawDatagramSocket, Uint8List)> pendingFromRemote = [];
  bool closing = false;

  _ComponentState(this.component);

  void close() {
    closing = true;
    extSub?.cancel();
    extSocket?.close();
    for (final t in tunnels.values) {
      t.close();
    }
    tunnels.clear();
    knownWebrtcPorts.clear();
    activeWebrtcPort = null;
    pendingFromRemote.clear();
  }
}

/// Bridges WebRTC's local loopback (`127.0.0.1`) host socket to the Android hotspot
/// interface (`swlan0` / `ap0`) via unmarked Dart UDP sockets so Linux policy routing
/// (`fwmark 0` -> hotspot table) delivers ICE/DTLS/SRTP packets to Wi-Fi hotspot clients.
class HotspotIceBridge {
  final String hotspotIp;
  final Future<RawDatagramSocket> Function(InternetAddress host, int port) _bindSocket;
  final CandidateInjector? onAutoCandidate;
  final Map<String, _ComponentState> _components = {};
  bool _closed = false;

  HotspotIceBridge({
    required this.hotspotIp,
    Future<RawDatagramSocket> Function(InternetAddress host, int port)? bindSocket,
    this.onAutoCandidate,
  }) : _bindSocket = bindSocket ?? ((host, port) => RawDatagramSocket.bind(host, port));

  Future<void> prepare() async {
    if (_closed) return;
    await _ensureExtSocket('1');
  }

  Future<_ComponentState> _ensureExtSocket(String component) async {
    final comp = _components.putIfAbsent(component, () => _ComponentState(component));
    if (comp.extSocket != null || comp.closing || _closed) return comp;
    final sock = await _bindSocket(InternetAddress(hotspotIp), 0);
    if (_closed || comp.closing) {
      sock.close();
      return comp;
    }
    comp.extSocket = sock;
    debugPrint('[HotspotIceBridge] bound ext UDP $hotspotIp:${sock.port} (comp=$component)');
    comp.extSub = sock.listen((event) {
      if (event != RawSocketEvent.read || _closed || comp.closing) return;
      while (true) {
        final dg = sock.receive();
        if (dg == null) break;
        final key = '${dg.address.address}:${dg.port}';
        final tunnel = comp.tunnels[key];
        if (tunnel != null) {
          _forwardToWebRtc(comp, tunnel.loSocket, dg.data);
        } else if (isPrivateLanIpv4(dg.address.address) && dg.address.address != hotspotIp) {
          unawaited(_createAutoTunnelAndForward(comp, dg.address, dg.port, Uint8List.fromList(dg.data)));
        }
      }
    });
    return comp;
  }

  void _safeSend(RawDatagramSocket? socket, List<int> data, InternetAddress address, int port) {
    if (socket == null || _closed) return;
    try {
      socket.send(data, address, port);
    } catch (_) {}
  }

  void _forwardToWebRtc(_ComponentState comp, RawDatagramSocket loSocket, Uint8List data) {
    final activePort = comp.activeWebrtcPort;
    if (activePort != null) {
      _safeSend(loSocket, data, InternetAddress.loopbackIPv4, activePort);
    } else if (comp.knownWebrtcPorts.isNotEmpty) {
      for (final port in comp.knownWebrtcPorts) {
        _safeSend(loSocket, data, InternetAddress.loopbackIPv4, port);
      }
    } else if (comp.pendingFromRemote.length < 16) {
      comp.pendingFromRemote.add((loSocket, Uint8List.fromList(data)));
    }
  }

  Future<void> _createAutoTunnelAndForward(
    _ComponentState comp,
    InternetAddress remoteAddr,
    int remotePort,
    Uint8List data,
  ) async {
    final key = '${remoteAddr.address}:$remotePort';
    if (comp.tunnels.containsKey(key) || _closed || comp.closing) return;
    final tunnel = await _ensureTunnel(comp, remoteAddr, remotePort);
    if (tunnel == null || _closed || comp.closing) return;
    final synth =
        'candidate:fbauto${tunnel.loSocket.port} ${comp.component} udp 2122260223 127.0.0.1 ${tunnel.loSocket.port} typ host generation 0';
    debugPrint('[HotspotIceBridge] auto-tunnel remote $key -> 127.0.0.1:${tunnel.loSocket.port}');
    if (onAutoCandidate != null) {
      await onAutoCandidate!(synth, '0', 0);
    }
    _forwardToWebRtc(comp, tunnel.loSocket, data);
  }

  Future<_PeerTunnel?> _ensureTunnel(
    _ComponentState comp,
    InternetAddress remoteAddr,
    int remotePort,
  ) async {
    final key = '${remoteAddr.address}:$remotePort';
    final existing = comp.tunnels[key];
    if (existing != null) return existing;
    final loSock = await _bindSocket(InternetAddress.loopbackIPv4, 0);
    if (_closed || comp.closing) {
      loSock.close();
      return null;
    }
    final already = comp.tunnels[key];
    if (already != null) {
      loSock.close();
      return already;
    }
    final tunnel = _PeerTunnel(
      remoteAddress: remoteAddr,
      remotePort: remotePort,
      loSocket: loSock,
    );
    comp.tunnels[key] = tunnel;
    tunnel.sub = loSock.listen((event) {
      if (event != RawSocketEvent.read || _closed || comp.closing) return;
      while (true) {
        final dg = loSock.receive();
        if (dg == null) break;
        comp.activeWebrtcPort = dg.port;
        comp.knownWebrtcPorts.add(dg.port);
        _safeSend(comp.extSocket, dg.data, remoteAddr, remotePort);
      }
    });
    return tunnel;
  }

  /// Rewrites a local `127.0.0.1` UDP host candidate to the hotspot IP + external UDP port.
  Future<String> rewriteLocalCandidate(String candidate) async {
    if (_closed) return candidate;
    final parsed = ParsedIceCandidate.tryParse(candidate);
    if (parsed == null ||
        parsed.protocol != 'udp' ||
        parsed.type != 'host' ||
        parsed.address != '127.0.0.1') {
      return candidate;
    }
    final comp = await _ensureExtSocket(parsed.component);
    final ext = comp.extSocket;
    if (ext == null || _closed) return candidate;
    comp.knownWebrtcPorts.add(parsed.port);
    if (comp.pendingFromRemote.isNotEmpty) {
      for (final (loSock, bytes) in comp.pendingFromRemote) {
        _safeSend(loSock, bytes, InternetAddress.loopbackIPv4, parsed.port);
      }
      comp.pendingFromRemote.clear();
    }
    final ufragSuffix = parsed.ufrag != null ? ' ufrag ${parsed.ufrag}' : '';
    final rewritten =
        '${parsed.foundation} ${parsed.component} udp ${parsed.priority} $hotspotIp ${ext.port} typ host generation 0$ufragSuffix';
    debugPrint('[HotspotIceBridge] rewriteLocal 127.0.0.1:${parsed.port} -> $hotspotIp:${ext.port} (comp=${parsed.component})');
    return rewritten;
  }

  /// Rewrites a remote private-LAN UDP host candidate to a local `127.0.0.1` tunnel port.
  Future<String> rewriteRemoteCandidate(String candidate) async {
    if (_closed) return candidate;
    final parsed = ParsedIceCandidate.tryParse(candidate);
    if (parsed == null ||
        parsed.protocol != 'udp' ||
        parsed.type != 'host' ||
        !isPrivateLanIpv4(parsed.address) ||
        parsed.address == hotspotIp ||
        parsed.address == '127.0.0.1') {
      return candidate;
    }
    final comp = await _ensureExtSocket(parsed.component);
    final tunnel = await _ensureTunnel(comp, InternetAddress(parsed.address), parsed.port);
    if (tunnel == null || _closed) return candidate;
    final ufragSuffix = parsed.ufrag != null ? ' ufrag ${parsed.ufrag}' : '';
    final rewritten =
        '${parsed.foundation}h ${parsed.component} udp 2122260223 127.0.0.1 ${tunnel.loSocket.port} typ host generation 0$ufragSuffix';
    debugPrint('[HotspotIceBridge] rewriteRemote ${parsed.address}:${parsed.port} -> 127.0.0.1:${tunnel.loSocket.port} (comp=${parsed.component})');
    return rewritten;
  }

  Future<void> close() async {
    _closed = true;
    for (final comp in _components.values) {
      comp.close();
    }
    _components.clear();
  }
}
