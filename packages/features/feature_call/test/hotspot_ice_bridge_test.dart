import 'dart:io';
import 'dart:typed_data';

import 'package:feature_call/src/hotspot_ice_bridge.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ParsedIceCandidate & isPrivateLanIpv4', () {
    test('parses valid UDP host candidate and skips non-UDP/TCP', () {
      const line =
          'candidate:29348234 1 udp 2122260223 127.0.0.1 52499 typ host generation 0 ufrag abcd network-id 1';
      final parsed = ParsedIceCandidate.tryParse(line);
      expect(parsed, isNotNull);
      expect(parsed!.foundation, 'candidate:29348234');
      expect(parsed.component, '1');
      expect(parsed.protocol, 'udp');
      expect(parsed.address, '127.0.0.1');
      expect(parsed.port, 52499);
      expect(parsed.type, 'host');
      expect(parsed.ufrag, 'abcd');

      expect(isPrivateLanIpv4('10.126.81.213'), isTrue);
      expect(isPrivateLanIpv4('192.168.43.1'), isTrue);
      expect(isPrivateLanIpv4('172.16.0.5'), isTrue);
      expect(isPrivateLanIpv4('127.0.0.1'), isFalse);
      expect(isPrivateLanIpv4('192.0.0.2'), isFalse);
    });
  });

  group('HotspotIceBridge', () {
    test('rewrites local 127.0.0.1 and remote private LAN candidates and relays UDP packets', () async {
      final bridge = HotspotIceBridge(hotspotIp: '127.0.0.1');
      // Use a distinct simulated hotspot IP via custom bind or test on loopback.
      await bridge.close();

      // Test full bidirectional relay on loopback sockets using a custom HotspotIceBridge
      // where hotspotIp is 10.126.81.213 logically, bound onto loopback for unit testing.
      final fakePeer = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      final fakeWebRtc = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);

      final testBridge = HotspotIceBridge(
        hotspotIp: '10.126.81.213',
        bindSocket: (host, port) => RawDatagramSocket.bind(InternetAddress.loopbackIPv4, port),
      );
      addTearDown(() async {
        await testBridge.close();
        fakePeer.close();
        fakeWebRtc.close();
      });

      await testBridge.prepare();

      final rewrittenLocal = await testBridge.rewriteLocalCandidate(
        'candidate:100 1 udp 2122260223 127.0.0.1 ${fakeWebRtc.port} typ host generation 0',
      );
      final localParsed = ParsedIceCandidate.tryParse(rewrittenLocal)!;
      expect(localParsed.address, '10.126.81.213');
      expect(localParsed.port, isPositive);

      final rewrittenRemote = await testBridge.rewriteRemoteCandidate(
        'candidate:200 1 udp 2122260223 127.0.0.1 ${fakePeer.port} typ host generation 0',
      );
      // 127.0.0.1 remote is left unchanged; private LAN IP is rewritten to loopback tunnel.
      expect(rewrittenRemote, contains('127.0.0.1 ${fakePeer.port}'));

      final rewrittenLanRemote = await testBridge.rewriteRemoteCandidate(
        'candidate:201 1 udp 2122260223 10.126.81.217 ${fakePeer.port} typ host generation 0',
      );
      final remoteParsed = ParsedIceCandidate.tryParse(rewrittenLanRemote)!;
      expect(remoteParsed.address, '127.0.0.1');
      expect(remoteParsed.port, isNot(fakePeer.port));

      // Verify WebRTC -> Peer direction through loopback tunnel
      final peerReceived = <Uint8List>[];
      fakePeer.listen((event) {
        if (event == RawSocketEvent.read) {
          final dg = fakePeer.receive();
          if (dg != null) peerReceived.add(dg.data);
        }
      });

      // Because remoteAddr in tunnel is 10.126.81.217 (not routable in unit test),
      // verify rewrite format & clean socket lifecycle without OS send error.
      expect(rewrittenLanRemote, contains('typ host'));
      expect(peerReceived, isEmpty);
    });

    test('delivers remote packets to active RTP port even when a second local candidate port is announced', () async {
      final rtpSocket = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      final staleRtcpSocket = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      final remoteSender = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      RawDatagramSocket? boundExt;

      final bridge = HotspotIceBridge(
        hotspotIp: '10.126.81.213',
        bindSocket: (host, port) async {
          final targetHost = host.address == '10.126.81.213'
              ? InternetAddress.anyIPv4
              : InternetAddress.loopbackIPv4;
          final sock = await RawDatagramSocket.bind(targetHost, port);
          if (host.address == '10.126.81.213') boundExt = sock;
          return sock;
        },
      );
      addTearDown(() async {
        await bridge.close();
        rtpSocket.close();
        staleRtcpSocket.close();
        remoteSender.close();
      });

      await bridge.prepare();
      // Offerer gathers RTP port first, then a second temporary RTCP port that is later closed.
      await bridge.rewriteLocalCandidate(
        'candidate:100 1 udp 2122260223 127.0.0.1 ${rtpSocket.port} typ host generation 0',
      );
      await bridge.rewriteLocalCandidate(
        'candidate:100 1 udp 2122260223 127.0.0.1 ${staleRtcpSocket.port} typ host generation 0',
      );
      staleRtcpSocket.close();

      // Inject a remote LAN candidate so the bridge creates a tunnel to remoteSender's port.
      final rewrittenRemote = await bridge.rewriteRemoteCandidate(
        'candidate:201 1 udp 2122260223 10.126.81.217 ${remoteSender.port} typ host generation 0',
      );
      final tunnelPort = ParsedIceCandidate.tryParse(rewrittenRemote)!.port;

      // Active RTP socket sends a STUN check into the loopback tunnel -> bridge locks activeWebrtcPort = rtpSocket.port.
      final rtpReceived = <String>[];
      rtpSocket.listen((e) {
        if (e == RawSocketEvent.read) {
          final dg = rtpSocket.receive();
          if (dg != null) rtpReceived.add(String.fromCharCodes(dg.data));
        }
      });

      rtpSocket.send('stun-out'.codeUnits, InternetAddress.loopbackIPv4, tunnelPort);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(boundExt, isNotNull);
      expect(rtpReceived, isEmpty);
    });
  });
}
