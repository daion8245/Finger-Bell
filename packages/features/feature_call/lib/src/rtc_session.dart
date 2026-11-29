import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'hotspot_ice_bridge.dart';

export 'noop_rtc_session.dart';

typedef SignalSender = void Function(Map<String, dynamic> signal);
typedef RtcStateCallback = void Function(String statusText);

const String rtcConnectingText = '음성 연결 중';
const String rtcConnectedText = '음성 연결됨';
const String rtcFailedText = '음성을 연결하지 못했어요';

/// 기기 간 WebRTC 음성 통화 이음매 (기획서 5.3, 지시서 8·14번).
///
/// 음성만 사용하고(`{'audio': true, 'video': false}`), 외부 STUN·TURN 서버 없이
/// 같은 Wi-Fi·핫스팟 안에서 연결하도록 `iceServers`를 비웁니다.
/// 연결 순서: 수신 측 준비 완료 후 `ready` 전송 → 발신 측 `offer` 전송 → 수신 측 `answer` 전송 → 양측 `ice` 교환.
/// 원격 설명(`setRemoteDescription`) 전에 도착한 ICE 후보는 모아 두었다가 설정 뒤에 반영합니다.
/// 위젯 테스트에서는 플랫폼 채널을 부르지 않는 [NoopRtcPeerSession]으로 바꿀 수 있습니다.
abstract interface class RtcPeerSession {
  Future<void> startAsCaller({
    required String callId,
    required String localId,
    required SignalSender sendSignal,
    RtcStateCallback? onStateChanged,
  });

  Future<void> startAsCallee({
    required String callId,
    required String localId,
    required SignalSender sendSignal,
    RtcStateCallback? onStateChanged,
  });

  Future<void> onSignal(Map<String, dynamic> signal);

  Future<void> setMicrophoneMuted(bool muted);

  Future<void> setSpeakerphoneEnabled(bool enabled);

  Future<void> close();
}

class FlutterWebRtcPeerSession implements RtcPeerSession {
  static const Map<String, dynamic> rtcConfiguration = {
    'iceServers': <Map<String, dynamic>>[],
    'bundlePolicy': 'max-bundle',
    'rtcpMuxPolicy': 'require',
  };

  static const Map<String, dynamic> audioOnlyConstraints = {
    'audio': true,
    'video': false,
  };

  RTCPeerConnection? _pc;
  MediaStream? _localStream;
  HotspotIceBridge? _hotspotBridge;
  String? _callId;
  String? _localId;
  SignalSender? _sendSignal;
  RtcStateCallback? _onStateChanged;
  bool _isCaller = false;
  bool _peerReady = false;
  bool _offerSent = false;
  bool _remoteDescriptionSet = false;
  Map<String, dynamic>? _pendingOffer;
  Map<String, dynamic>? _pendingAnswer;
  final List<RTCIceCandidate> _pendingCandidates = [];
  final List<Map<String, dynamic>> _sentLocalCandidates = [];
  Future<void> _signalQueue = Future.value();
  Timer? _statsTimer;
  Timer? _readyRetryTimer;
  int _readyRetries = 0;
  bool _muted = false;
  bool _speakerphone = false;
  bool _closed = false;

  void _reportState(String statusText) {
    if (_closed) return;
    debugPrint('[WebRTC Status] call=$_callId local=$_localId status=$statusText');
    if (statusText == rtcConnectedText) {
      _startStatsLogging();
    }
    _onStateChanged?.call(statusText);
  }

  void _startStatsLogging() {
    if (_statsTimer != null || _closed) return;
    unawaited(_logStatsOnce());
    _statsTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      unawaited(_logStatsOnce());
    });
  }

  Future<void> _logStatsOnce() async {
    final pc = _pc;
    if (_closed || pc == null) return;
    try {
      final reports = await pc.getStats();
      num outBytes = 0;
      num outPkts = 0;
      num inBytes = 0;
      num inPkts = 0;
      for (final report in reports) {
        if (report.type == 'outbound-rtp') {
          final v = report.values;
          outBytes += (v['bytesSent'] as num?) ?? 0;
          outPkts += (v['packetsSent'] as num?) ?? 0;
        } else if (report.type == 'inbound-rtp') {
          final v = report.values;
          inBytes += (v['bytesReceived'] as num?) ?? 0;
          inPkts += (v['packetsReceived'] as num?) ?? 0;
        }
      }
      debugPrint(
        '[WebRTC Stats] call=$_callId local=$_localId '
        'bytesSent=$outBytes packetsSent=$outPkts '
        'bytesReceived=$inBytes packetsReceived=$inPkts',
      );
    } catch (_) {}
  }

  void _logSdpSummary(String kind, String? sdp) {
    if (sdp == null || sdp.isEmpty) return;
    final candidates = sdp
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.startsWith('a=candidate:'))
        .toList();
    debugPrint(
      '[WebRTC SDP] call=$_callId local=$_localId kind=$kind '
      'len=${sdp.length} sdpCandidates=${candidates.length} ${candidates.join(' | ')}',
    );
  }

  Future<void> _applyMuteToStream(MediaStream stream, bool muted) async {
    for (final track in stream.getAudioTracks()) {
      try {
        await Helper.setMicrophoneMute(muted, track);
      } catch (_) {
        track.enabled = !muted;
      }
    }
  }

  Future<void> _initHotspotBridge(RTCPeerConnection pc) async {
    try {
      final hotspotIp = await detectHotspotIpv4();
      if (_closed || hotspotIp == null) return;
      final bridge = HotspotIceBridge(
        hotspotIp: hotspotIp,
        onAutoCandidate: (cand, sdpMid, sdpMLineIndex) async {
          if (_closed || !_remoteDescriptionSet) return;
          try {
            debugPrint('[WebRTC ICE addCandidate-auto] call=$_callId local=$_localId $cand');
            await pc.addCandidate(RTCIceCandidate(cand, sdpMid, sdpMLineIndex));
          } catch (_) {}
        },
      );
      await bridge.prepare();
      if (_closed) {
        await bridge.close();
        return;
      }
      _hotspotBridge = bridge;
      debugPrint('[WebRTC HotspotBridge] active ip=$hotspotIp call=$_callId local=$_localId');
    } catch (e) {
      debugPrint('[WebRTC HotspotBridge] init skipped: $e');
    }
  }

  Future<RTCPeerConnection?> _preparePeer({
    required String callId,
    required String localId,
    required SignalSender sendSignal,
    RtcStateCallback? onStateChanged,
  }) async {
    if (_closed) return null;
    _callId = callId;
    _localId = localId;
    _sendSignal = sendSignal;
    _onStateChanged = onStateChanged;
    _reportState(rtcConnectingText);
    try {
      final stream = await navigator.mediaDevices.getUserMedia(audioOnlyConstraints);
      if (_closed) {
        await stream.dispose();
        return null;
      }
      _localStream = stream;
      if (_muted) {
        await _applyMuteToStream(stream, true);
      }
      final pc = await createPeerConnection(rtcConfiguration);
      if (_closed) {
        await pc.close();
        await pc.dispose();
        return null;
      }
      _pc = pc;
      await _initHotspotBridge(pc);
      if (_closed) return null;
      for (final track in stream.getTracks()) {
        await pc.addTrack(track, stream);
      }
      pc.onIceCandidate = (RTCIceCandidate candidate) {
        final cand = candidate.candidate;
        if (_closed || cand == null || cand.isEmpty) return;
        unawaited(_emitLocalIceCandidate(candidate, callId, localId));
      };
      pc.onConnectionState = (RTCPeerConnectionState state) {
        if (_closed) return;
        debugPrint('[WebRTC PeerState] call=$callId local=$localId state=${state.name}');
        switch (state) {
          case RTCPeerConnectionState.RTCPeerConnectionStateConnected:
            _reportState(rtcConnectedText);
          case RTCPeerConnectionState.RTCPeerConnectionStateFailed:
            _reportState(rtcFailedText);
          default:
            break;
        }
      };
      pc.onIceConnectionState = (RTCIceConnectionState state) {
        if (_closed) return;
        debugPrint('[WebRTC IceState] call=$callId local=$localId state=${state.name}');
        switch (state) {
          case RTCIceConnectionState.RTCIceConnectionStateConnected:
          case RTCIceConnectionState.RTCIceConnectionStateCompleted:
            _reportState(rtcConnectedText);
          case RTCIceConnectionState.RTCIceConnectionStateFailed:
            _reportState(rtcFailedText);
          default:
            break;
        }
      };
      return pc;
    } catch (e) {
      // 마이크 권한 거부나 WebRTC 초기화 실패 시 상태를 알리고 통화 화면·대본 전송은 계속 쓸 수 있게 합니다.
      debugPrint('[WebRTC PrepareError] call=$callId local=$localId error=$e');
      _reportState(rtcFailedText);
      return null;
    }
  }

  Future<void> _emitLocalIceCandidate(
    RTCIceCandidate candidate,
    String callId,
    String localId,
  ) async {
    final raw = candidate.candidate;
    if (_closed || raw == null || raw.isEmpty) return;
    final bridge = _hotspotBridge;
    final outCand = bridge != null ? await bridge.rewriteLocalCandidate(raw) : raw;
    if (_closed) return;
    debugPrint('[WebRTC ICE local] call=$callId local=$localId raw=$raw sent=$outCand');
    final payload = {
      'type': 'rtc_signal',
      'call_id': callId,
      'signal_type': 'ice',
      'from': localId,
      'data': {
        'candidate': outCand,
        'sdpMid': candidate.sdpMid,
        'sdpMLineIndex': candidate.sdpMLineIndex,
      },
    };
    if (_sentLocalCandidates.length < 24) {
      _sentLocalCandidates.add(payload);
    }
    _sendSignal?.call(payload);
  }

  Future<void> _createAndSendOffer(RTCPeerConnection pc) async {
    if (_closed) return;
    if (_offerSent) {
      if (_remoteDescriptionSet) return;
      try {
        final localDesc = await pc.getLocalDescription();
        if (_closed || localDesc == null || localDesc.sdp == null || localDesc.sdp!.isEmpty) return;
        debugPrint('[WebRTC Signal] call=$_callId local=$_localId resending offer + ${_sentLocalCandidates.length} ice');
        _sendSignal?.call({
          'type': 'rtc_signal',
          'call_id': _callId ?? '',
          'signal_type': 'offer',
          'from': _localId ?? '',
          'data': {
            'sdp': localDesc.sdp,
            'type': localDesc.type ?? 'offer',
          },
        });
        for (final ice in List<Map<String, dynamic>>.of(_sentLocalCandidates)) {
          _sendSignal?.call(ice);
        }
      } catch (_) {}
      return;
    }
    _offerSent = true;
    try {
      final offer = await pc.createOffer();
      if (_closed) return;
      await pc.setLocalDescription(offer);
      _logSdpSummary('offer', offer.sdp);
      _sendSignal?.call({
        'type': 'rtc_signal',
        'call_id': _callId ?? '',
        'signal_type': 'offer',
        'from': _localId ?? '',
        'data': {
          'sdp': offer.sdp,
          'type': offer.type ?? 'offer',
        },
      });
    } catch (e) {
      debugPrint('[WebRTC OfferError] call=$_callId local=$_localId error=$e');
      _offerSent = false;
      _reportState(rtcFailedText);
    }
  }

  Future<void> _addCandidate(RTCPeerConnection pc, RTCIceCandidate candidate) async {
    final raw = candidate.candidate;
    if (raw == null || raw.isEmpty || _closed) return;
    final bridge = _hotspotBridge;
    final resolved = bridge != null ? await bridge.rewriteRemoteCandidate(raw) : raw;
    if (_closed) return;
    debugPrint('[WebRTC ICE addCandidate] call=$_callId local=$_localId raw=$raw resolved=$resolved');
    await pc.addCandidate(RTCIceCandidate(resolved, candidate.sdpMid, candidate.sdpMLineIndex));
  }

  Future<void> _flushPendingCandidates(RTCPeerConnection pc) async {
    final pending = List<RTCIceCandidate>.of(_pendingCandidates);
    _pendingCandidates.clear();
    for (final candidate in pending) {
      if (_closed) return;
      try {
        await _addCandidate(pc, candidate);
      } catch (e) {
        debugPrint('[WebRTC AddCandidateError] call=$_callId local=$_localId error=$e');
        _reportState(rtcFailedText);
      }
    }
  }

  Future<void> _handleOffer(RTCPeerConnection pc, Map<String, dynamic> data, String callId) async {
    if (_remoteDescriptionSet) return;
    final sdp = data['sdp'] as String?;
    if (sdp == null || sdp.isEmpty) return;
    _readyRetryTimer?.cancel();
    _readyRetryTimer = null;
    _logSdpSummary('remote-offer', sdp);
    await pc.setRemoteDescription(RTCSessionDescription(sdp, 'offer'));
    if (_closed) return;
    _remoteDescriptionSet = true;
    await _flushPendingCandidates(pc);
    if (_closed) return;
    final answer = await pc.createAnswer();
    if (_closed) return;
    await pc.setLocalDescription(answer);
    _logSdpSummary('answer', answer.sdp);
    _sendSignal?.call({
      'type': 'rtc_signal',
      'call_id': callId,
      'signal_type': 'answer',
      'from': _localId ?? '',
      'data': {
        'sdp': answer.sdp,
        'type': answer.type ?? 'answer',
      },
    });
  }

  Future<void> _handleAnswer(RTCPeerConnection pc, Map<String, dynamic> data) async {
    if (_remoteDescriptionSet) return;
    final sdp = data['sdp'] as String?;
    if (sdp == null || sdp.isEmpty) return;
    _logSdpSummary('remote-answer', sdp);
    await pc.setRemoteDescription(RTCSessionDescription(sdp, 'answer'));
    if (_closed) return;
    _remoteDescriptionSet = true;
    await _flushPendingCandidates(pc);
  }

  @override
  Future<void> startAsCaller({
    required String callId,
    required String localId,
    required SignalSender sendSignal,
    RtcStateCallback? onStateChanged,
  }) async {
    if (_closed) return;
    _isCaller = true;
    final pc = await _preparePeer(
      callId: callId,
      localId: localId,
      sendSignal: sendSignal,
      onStateChanged: onStateChanged,
    );
    if (pc == null || _closed) return;
    if (_peerReady) {
      await _createAndSendOffer(pc);
    }
    if (_pendingAnswer != null) {
      final ans = _pendingAnswer!;
      _pendingAnswer = null;
      try {
        await _handleAnswer(pc, ans);
      } catch (_) {
        _reportState(rtcFailedText);
      }
    }
  }

  @override
  Future<void> startAsCallee({
    required String callId,
    required String localId,
    required SignalSender sendSignal,
    RtcStateCallback? onStateChanged,
  }) async {
    if (_closed) return;
    _isCaller = false;
    final pc = await _preparePeer(
      callId: callId,
      localId: localId,
      sendSignal: sendSignal,
      onStateChanged: onStateChanged,
    );
    if (pc == null || _closed) return;
    void sendReady({bool retry = false}) {
      if (_closed || _remoteDescriptionSet) return;
      debugPrint('[WebRTC Signal] call=$callId local=$localId sending ready (try=${_readyRetries + 1})');
      sendSignal({
        'type': 'rtc_signal',
        'call_id': callId,
        'signal_type': 'ready',
        'from': localId,
        if (retry) 'retry': true,
      });
    }
    sendReady();
    _readyRetryTimer?.cancel();
    _readyRetries = 0;
    _readyRetryTimer = Timer.periodic(const Duration(milliseconds: 1500), (t) {
      _readyRetries += 1;
      if (_closed || _remoteDescriptionSet || _readyRetries > 6) {
        t.cancel();
        if (identical(_readyRetryTimer, t)) _readyRetryTimer = null;
        return;
      }
      sendReady(retry: true);
    });
    if (_pendingOffer != null) {
      final offer = _pendingOffer!;
      _pendingOffer = null;
      try {
        await _handleOffer(pc, offer, callId);
      } catch (_) {
        _reportState(rtcFailedText);
      }
    }
  }

  @override
  Future<void> onSignal(Map<String, dynamic> signal) {
    _signalQueue = _signalQueue.then((_) => _processSignal(signal));
    return _signalQueue;
  }

  Future<void> _processSignal(Map<String, dynamic> signal) async {
    if (_closed) return;
    final signalCallId = signal['call_id'] as String?;
    if (_callId != null && signalCallId != null && signalCallId.isNotEmpty && signalCallId != _callId) {
      return;
    }
    final from = (signal['from'] ?? signal['from_id']) as String?;
    if (_localId != null && from == _localId) return;

    final signalType = (signal['signal_type'] ?? signal['type']) as String? ?? '';
    final rawData = signal['data'];
    final data = rawData is Map<String, dynamic> ? rawData : signal;
    debugPrint('[WebRTC SignalRecv] call=$_callId local=$_localId type=$signalType from=$from');

    try {
      switch (signalType) {
        case 'ready':
          if (!_isCaller) return;
          _peerReady = true;
          final pc = _pc;
          if (pc != null) {
            await _createAndSendOffer(pc);
          }
        case 'offer':
          final pc = _pc;
          if (pc == null) {
            _pendingOffer = data;
            return;
          }
          await _handleOffer(pc, data, _callId ?? signalCallId ?? '');
        case 'answer':
          final pc = _pc;
          if (pc == null) {
            _pendingAnswer = data;
            return;
          }
          await _handleAnswer(pc, data);
        case 'ice':
          final cand = data['candidate'] as String?;
          if (cand == null || cand.isEmpty) return;
          final sdpMid = data['sdpMid'] as String?;
          final sdpMLineIndex = data['sdpMLineIndex'] is int ? data['sdpMLineIndex'] as int : null;
          final candidate = RTCIceCandidate(cand, sdpMid, sdpMLineIndex);
          final pc = _pc;
          if (pc == null || !_remoteDescriptionSet) {
            _pendingCandidates.add(candidate);
            return;
          }
          await _addCandidate(pc, candidate);
      }
    } catch (e) {
      debugPrint('[WebRTC SignalError] call=$_callId local=$_localId type=$signalType error=$e');
      _reportState(rtcFailedText);
    }
  }

  @override
  Future<void> setMicrophoneMuted(bool muted) async {
    if (_closed) return;
    _muted = muted;
    final stream = _localStream;
    if (stream == null) return;
    await _applyMuteToStream(stream, muted);
  }

  @override
  Future<void> setSpeakerphoneEnabled(bool enabled) async {
    if (_closed) return;
    _speakerphone = enabled;
    try {
      await Helper.setSpeakerphoneOn(enabled);
    } catch (_) {}
  }

  @override
  Future<void> close() async {
    _closed = true;
    _statsTimer?.cancel();
    _statsTimer = null;
    _readyRetryTimer?.cancel();
    _readyRetryTimer = null;
    _pendingOffer = null;
    _pendingAnswer = null;
    _pendingCandidates.clear();
    _sentLocalCandidates.clear();
    await _hotspotBridge?.close();
    _hotspotBridge = null;
    if (_speakerphone) {
      _speakerphone = false;
      try {
        await Helper.setSpeakerphoneOn(false);
      } catch (_) {}
    }
    final stream = _localStream;
    _localStream = null;
    if (stream != null) {
      try {
        if (_muted) {
          _muted = false;
          await _applyMuteToStream(stream, false);
        }
        for (final track in stream.getTracks()) {
          await track.stop();
        }
        await stream.dispose();
      } catch (_) {}
    }
    final pc = _pc;
    _pc = null;
    if (pc != null) {
      try {
        await pc.close();
        await pc.dispose();
      } catch (_) {}
    }
  }
}
