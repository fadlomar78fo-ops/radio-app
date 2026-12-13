import 'dart:async';
import 'dart:convert';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

class BroadcastStats {
  final double rttMs;
  final double jitterMs;
  final double packetLossPercent;
  final int bitrateKbps;
  final String qualityLabel;

  BroadcastStats({
    this.rttMs = 0,
    this.jitterMs = 0,
    this.packetLossPercent = 0,
    this.bitrateKbps = 64,
    this.qualityLabel = 'STANDBY',
  });
}

class BroadcastWebRtcEngine {
  RTCPeerConnection? _peerConnection;
  MediaStream? _localStream;
  WebSocketChannel? _wsClient;
  Timer? _statsTimer;
  Timer? _watchdogTimer;

  bool isStereo = false;
  int targetBitrateKbps = 64;
  double playoutDelaySeconds = 0.5;
  bool _isTransmitter = true;
  bool _shouldBeConnected = false;
  String _studioIp = '';

  final Function(BroadcastStats stats) onStatsUpdated;
  final Function(String state) onConnectionState;
  final Function(MediaStream stream)? onRemoteStream;

  BroadcastWebRtcEngine({
    required this.onStatsUpdated,
    required this.onConnectionState,
    this.onRemoteStream,
  });

  String _mungeOpusSdp(String sdp) {
    final lines = sdp.split('\r\n');
    String? opusPayloadType;

    for (final line in lines) {
      if (line.startsWith('a=rtpmap:') && line.toLowerCase().contains('opus/48000')) {
        opusPayloadType = line.split(':')[1].split(' ')[0];
        break;
      }
    }

    if (opusPayloadType == null) return sdp;

    final stereoFlag = isStereo ? '1' : '0';
    final maxBitrateBps = targetBitrateKbps * 1000;
    final opusParams =
        'minptime=10;useinbandfec=1;usedtx=0;stereo=$stereoFlag;sprop-stereo=$stereoFlag;maxaveragebitrate=$maxBitrateBps;cbr=0';

    final modifiedLines = <String>[];
    bool fmtpFound = false;

    for (final line in lines) {
      if (line.startsWith('a=fmtp:$opusPayloadType')) {
        modifiedLines.add('$line;$opusParams');
        fmtpFound = true;
      } else {
        modifiedLines.add(line);
      }
    }

    if (!fmtpFound) {
      modifiedLines.add('a=fmtp:$opusPayloadType $opusParams');
    }

    return modifiedLines.join('\r\n');
  }

  Future<List<MediaDeviceInfo>> getAudioDevices() async {
    return await navigator.mediaDevices.enumerateDevices();
  }

  Future<void> initPeerConnection() async {
    await _peerConnection?.close();

    final config = <String, dynamic>{
      'iceServers': [],
      'sdpSemantics': 'unified-plan',
    };

    _peerConnection = await createPeerConnection(config);

    _peerConnection!.onIceConnectionState = (RTCIceConnectionState state) {
      onConnectionState(state.name.toUpperCase());
      if (state == RTCIceConnectionState.RTCIceConnectionStateDisconnected ||
          state == RTCIceConnectionState.RTCIceConnectionStateFailed) {
        _triggerWatchdogReconnect();
      }
    };

    _peerConnection!.onTrack = (RTCTrackEvent event) {
      if (event.streams.isNotEmpty) {
        _applyJitterBuffer(event.receiver);
        onRemoteStream?.call(event.streams[0]);
      }
    };

    _startTelemetryLoop();
  }

  Future<void> _applyJitterBuffer(RTCRtpReceiver receiver) async {
    try {
      await (receiver as dynamic).setPlayoutDelayHint(playoutDelaySeconds);
    } catch (_) {}
  }

  Future<void> startTransmitter({
    required String studioTailscaleIp,
    String? selectedDeviceId,
  }) async {
    _isTransmitter = true;
    _shouldBeConnected = true;
    _studioIp = studioTailscaleIp.trim();

    await initPeerConnection();

    final mediaConstraints = <String, dynamic>{
      'audio': {
        if (selectedDeviceId != null) 'deviceId': selectedDeviceId,
        'sampleRate': 48000,
        'channelCount': isStereo ? 2 : 1,
        'echoCancellation': false,
        'noiseSuppression': false,
        'autoGainControl': false,
      },
      'video': false,
    };

    _localStream = await navigator.mediaDevices.getUserMedia(mediaConstraints);
    for (var track in _localStream!.getAudioTracks()) {
      await _peerConnection!.addTrack(track, _localStream!);
    }

    await _connectSignalingAndOffer();
  }

  Future<void> _connectSignalingAndOffer() async {
    try {
      onConnectionState('CONNECTING TO STUDIO...');
      _wsClient = WebSocketChannel.connect(Uri.parse('ws://$_studioIp:8080'));

      _peerConnection!.onIceCandidate = (RTCIceCandidate candidate) {
        _wsClient?.sink.add(jsonEncode({
          'type': 'candidate',
          'candidate': candidate.toMap(),
        }));
      };

      _wsClient!.stream.listen(
        (message) async {
          final data = jsonDecode(message as String);
          if (data['type'] == 'answer') {
            final mungedSdp = _mungeOpusSdp(data['sdp']);
            await _peerConnection!.setRemoteDescription(
              RTCSessionDescription(mungedSdp, 'answer'),
            );
          } else if (data['type'] == 'candidate') {
            final c = data['candidate'];
            await _peerConnection!.addCandidate(
              RTCIceCandidate(c['candidate'], c['sdpMid'], c['sdpMLineIndex']),
            );
          }
        },
        onDone: () => _triggerWatchdogReconnect(),
        onError: (_) => _triggerWatchdogReconnect(),
      );

      final offer = await _peerConnection!.createOffer();
      final mungedOfferSdp = _mungeOpusSdp(offer.sdp!);
      await _peerConnection!.setLocalDescription(
        RTCSessionDescription(mungedOfferSdp, 'offer'),
      );

      _wsClient!.sink.add(jsonEncode({
        'type': 'offer',
        'sdp': mungedOfferSdp,
      }));
    } catch (e) {
      onConnectionState('NETWORK ERROR - RETRYING...');
      _triggerWatchdogReconnect();
    }
  }

  Future<void> handleIncomingSignaling(
    Map<String, dynamic> data,
    Function(Map<String, dynamic>) sendResponse,
  ) async {
    _isTransmitter = false;
    if (data['type'] == 'offer') {
      await initPeerConnection();

      _peerConnection!.onIceCandidate = (RTCIceCandidate candidate) {
        sendResponse({
          'type': 'candidate',
          'candidate': candidate.toMap(),
        });
      };

      final mungedOffer = _mungeOpusSdp(data['sdp']);
      await _peerConnection!.setRemoteDescription(
        RTCSessionDescription(mungedOffer, 'offer'),
      );

      final answer = await _peerConnection!.createAnswer();
      final mungedAnswer = _mungeOpusSdp(answer.sdp!);
      await _peerConnection!.setLocalDescription(
        RTCSessionDescription(mungedAnswer, 'answer'),
      );

      sendResponse({
        'type': 'answer',
        'sdp': mungedAnswer,
      });
    } else if (data['type'] == 'candidate') {
      final c = data['candidate'];
      await _peerConnection?.addCandidate(
        RTCIceCandidate(c['candidate'], c['sdpMid'], c['sdpMLineIndex']),
      );
    }
  }

  void _triggerWatchdogReconnect() {
    if (!_shouldBeConnected || !_isTransmitter) return;
    if (_watchdogTimer?.isActive ?? false) return;

    _watchdogTimer = Timer(const Duration(seconds: 3), () async {
      if (_shouldBeConnected) {
        onConnectionState('AUTO-RECONNECTING 4G...');
        await startTransmitter(studioTailscaleIp: _studioIp);
      }
    });
  }

  void _startTelemetryLoop() {
    _statsTimer?.cancel();
    int lastPacketsLost = 0;
    int lastPacketsSent = 0;

    _statsTimer = Timer.periodic(const Duration(seconds: 2), (_) async {
      if (_peerConnection == null) return;
      final reports = await _peerConnection!.getStats();

      double rtt = 0;
      double jitter = 0;
      double lossPercent = 0;

      for (final report in reports) {
        final values = report.values;
        if (report.type == 'candidate-pair' && values['state'] == 'succeeded') {
          rtt = ((values['currentRoundTripTime'] ?? 0) as num).toDouble() * 1000;
        }
        if (report.type == 'outbound-rtp' || report.type == 'inbound-rtp') {
          if (values['jitter'] != null) {
            jitter = (values['jitter'] as num).toDouble() * 1000;
          }
          final lost = ((values['packetsLost'] ?? 0) as num).toInt();
          final total = ((values['packetsSent'] ?? values['packetsReceived'] ?? 0) as num).toInt();
          final deltaTotal = total - lastPacketsSent;
          final deltaLost = lost - lastPacketsLost;

          if (deltaTotal > 0) {
            lossPercent = (deltaLost / deltaTotal) * 100;
          }
          lastPacketsLost = lost;
          lastPacketsSent = total;
        }
      }

      if (_isTransmitter) {
        if (lossPercent > 5.0 || rtt > 350) {
          targetBitrateKbps = 32;
        } else if (lossPercent > 1.5 || rtt > 180) {
          targetBitrateKbps = 48;
        } else {
          targetBitrateKbps = isStereo ? 96 : 64;
        }
        await _updateSenderBitrate(targetBitrateKbps * 1000);
      }

      String quality = 'EXCELLENT';
      if (lossPercent > 5 || rtt > 350) {
        quality = 'UNSTABLE 4G (FEC ACTIVE)';
      } else if (lossPercent > 1 || rtt > 150) {
        quality = 'MODERATE';
      }

      onStatsUpdated(BroadcastStats(
        rttMs: rtt,
        jitterMs: jitter,
        packetLossPercent: lossPercent.clamp(0, 100),
        bitrateKbps: targetBitrateKbps,
        qualityLabel: quality,
      ));
    });
  }

  Future<void> _updateSenderBitrate(int maxBitrateBps) async {
    final senders = await _peerConnection?.getSenders() ?? [];
    for (final sender in senders) {
      if (sender.track?.kind == 'audio') {
        final params = sender.parameters;
        if (params.encodings != null && params.encodings!.isNotEmpty) {
          params.encodings![0].maxBitrate = maxBitrateBps;
          await sender.setParameters(params);
        }
      }
    }
  }

  void setMute(bool mute) {
    _localStream?.getAudioTracks().forEach((track) {
      track.enabled = !mute;
    });
  }

  Future<void> stopAll() async {
    _shouldBeConnected = false;
    _statsTimer?.cancel();
    _watchdogTimer?.cancel();
