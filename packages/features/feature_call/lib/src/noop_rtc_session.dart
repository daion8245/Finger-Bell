import 'rtc_session.dart';

class NoopRtcPeerSession implements RtcPeerSession {
  final bool simulateFailure;
  bool startedAsCaller = false;
  bool startedAsCallee = false;
  bool closed = false;
  bool muted = false;
  bool speakerphoneEnabled = false;
  bool remoteDescriptionSet = false;
  String? lastStatus;
  final List<Map<String, dynamic>> receivedSignals = [];
  final List<Map<String, dynamic>> pendingIceCandidates = [];
  final List<Map<String, dynamic>> appliedIceCandidates = [];

  String? _callId;
  String? _localId;
  SignalSender? _sendSignal;
  RtcStateCallback? _onStateChanged;
  bool _peerReady = false;
  bool _offerSent = false;

  NoopRtcPeerSession({this.simulateFailure = false});

  void _report(String status) {
    if (closed) return;
    lastStatus = status;
    _onStateChanged?.call(status);
  }

  void _sendOffer() {
    if (closed || simulateFailure || !startedAsCaller || _offerSent) return;
    _offerSent = true;
    _sendSignal?.call({
      'type': 'rtc_signal',
      'call_id': _callId ?? '',
      'signal_type': 'offer',
      'from': _localId ?? '',
      'data': const {
        'sdp': 'v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\n',
        'type': 'offer',
      },
    });
  }

  void _flushIce() {
    if (pendingIceCandidates.isEmpty) return;
    appliedIceCandidates.addAll(pendingIceCandidates);
    pendingIceCandidates.clear();
  }

  @override
  Future<void> startAsCaller({
    required String callId,
    required String localId,
    required SignalSender sendSignal,
    RtcStateCallback? onStateChanged,
  }) async {
    if (closed) return;
    startedAsCaller = true;
    _callId = callId;
    _localId = localId;
    _sendSignal = sendSignal;
    _onStateChanged = onStateChanged;
    if (simulateFailure) {
      _report(rtcFailedText);
      return;
    }
    _report(rtcConnectingText);
    if (_peerReady) {
      _sendOffer();
    }
  }

  @override
  Future<void> startAsCallee({
    required String callId,
    required String localId,
    required SignalSender sendSignal,
    RtcStateCallback? onStateChanged,
  }) async {
    if (closed) return;
    startedAsCallee = true;
    _callId = callId;
    _localId = localId;
    _sendSignal = sendSignal;
    _onStateChanged = onStateChanged;
    if (simulateFailure) {
      _report(rtcFailedText);
      return;
    }
    _report(rtcConnectingText);
    sendSignal({
      'type': 'rtc_signal',
      'call_id': callId,
      'signal_type': 'ready',
      'from': localId,
    });
  }

  @override
  Future<void> onSignal(Map<String, dynamic> signal) async {
    if (closed) return;
    final signalCallId = signal['call_id'] as String?;
    if (_callId != null && signalCallId != null && signalCallId.isNotEmpty && signalCallId != _callId) {
      return;
    }
    final from = (signal['from'] ?? signal['from_id']) as String?;
    if (_localId != null && from == _localId) return;

    receivedSignals.add(signal);
    if (simulateFailure) return;

    final signalType = (signal['signal_type'] ?? signal['type']) as String? ?? '';
    final rawData = signal['data'];
    final data = rawData is Map<String, dynamic> ? rawData : signal;

    switch (signalType) {
      case 'ready':
        if (!startedAsCaller) return;
        _peerReady = true;
        _sendOffer();
      case 'offer':
        final sdp = data['sdp'] as String?;
        if (sdp == null || sdp.isEmpty) return;
        remoteDescriptionSet = true;
        _flushIce();
        _sendSignal?.call({
          'type': 'rtc_signal',
          'call_id': _callId ?? signalCallId ?? '',
          'signal_type': 'answer',
          'from': _localId ?? '',
          'data': const {
            'sdp': 'v=0\r\no=- 2 2 IN IP4 127.0.0.1\r\n',
            'type': 'answer',
          },
        });
        _report(rtcConnectedText);
      case 'answer':
        final sdp = data['sdp'] as String?;
        if (sdp == null || sdp.isEmpty) return;
        remoteDescriptionSet = true;
        _flushIce();
        _report(rtcConnectedText);
      case 'ice':
        final cand = data['candidate'] as String?;
        if (cand == null || cand.isEmpty) return;
        if (!remoteDescriptionSet) {
          pendingIceCandidates.add(data);
        } else {
          appliedIceCandidates.add(data);
        }
    }
  }

  @override
  Future<void> setMicrophoneMuted(bool muted) async {
    if (closed) return;
    this.muted = muted;
  }

  @override
  Future<void> setSpeakerphoneEnabled(bool enabled) async {
    if (closed) return;
    speakerphoneEnabled = enabled;
  }

  @override
  Future<void> close() async {
    closed = true;
    muted = false;
    speakerphoneEnabled = false;
    pendingIceCandidates.clear();
  }
}
