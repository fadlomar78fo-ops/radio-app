import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'signaling_server.dart';
import 'webrtc_engine.dart';
import 'audio_recorder_service.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const RadioLinkProApp());
}

class RadioLinkProApp extends StatelessWidget {
  const RadioLinkProApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'RadioLink Pro',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: const Color(0xFF0F172A),
        primaryColor: const Color(0xFFEF4444),
        cardColor: const Color(0xFF1E293B),
      ),
      home: const BroadcastConsoleScreen(),
    );
  }
}

class BroadcastConsoleScreen extends StatefulWidget {
  const BroadcastConsoleScreen({super.key});

  @override
  State<BroadcastConsoleScreen> createState() => _BroadcastConsoleScreenState();
}

class _BroadcastConsoleScreenState extends State<BroadcastConsoleScreen> {
  bool isTransmitterMode = true;
  bool isLive = false;
  bool isMuted = false;
  bool isStereo = false;
  double stabilityBufferSec = 0.5;
  String connectionStatus = 'IDLE / READY';
  BroadcastStats stats = BroadcastStats();
  String? backupFileSaved;

  final TextEditingController _ipController = TextEditingController(text: '100.');
  List<MediaDeviceInfo> _audioInputs = [];
  List<MediaDeviceInfo> _audioOutputs = [];
  String? _selectedInputId;
  String? _selectedOutputId;

  late BroadcastWebRtcEngine _rtcEngine;
  EmbeddedSignalingServer? _signalingServer;
  final LocalBackupRecorder _backupRecorder = LocalBackupRecorder();
  final RTCVideoRenderer _remoteAudioRenderer = RTCVideoRenderer();

  @override
  void initState() {
    super.initState();
    _initSystem();
  }

  Future<void> _initSystem() async {
    await _remoteAudioRenderer.initialize();
    if (Platform.isAndroid) {
      await [
        Permission.microphone,
        Permission.notification,
      ].request();
    }

    final prefs = await SharedPreferences.getInstance();
    _ipController.text = prefs.getString('studio_tailscale_ip') ?? '100.64.0.1';

    _rtcEngine = BroadcastWebRtcEngine(
      onStatsUpdated: (newStats) {
        if (mounted) setState(() => stats = newStats);
      },
      onConnectionState: (state) {
        if (mounted) setState(() => connectionStatus = state);
      },
      onRemoteStream: (stream) async {
        _remoteAudioRenderer.srcObject = stream;
        if (_selectedOutputId != null) {
          await Helper.selectAudioOutput(_selectedOutputId!);
        }
      },
    );

    await _loadDevices();
  }

  Future<void> _loadDevices() async {
    final devices = await _rtcEngine.getAudioDevices();
    setState(() {
      _audioInputs = devices.where((d) => d.kind == 'audioinput').toList();
      _audioOutputs = devices.where((d) => d.kind == 'audiooutput').toList();

      for (final d in _audioInputs) {
        if (d.label.toLowerCase().contains('zoom') || d.label.toLowerCase().contains('h6')) {
          _selectedInputId = d.deviceId;
          break;
        }
      }
      _selectedInputId ??= _audioInputs.isNotEmpty ? _audioInputs.first.deviceId : null;
      _selectedOutputId = _audioOutputs.isNotEmpty ? _audioOutputs.first.deviceId : null;
    });
  }

  Future<void> _toggleLiveBroadcast() async {
    if (isLive) {
      await _rtcEngine.stopAll();
      await _signalingServer?.stop();
      final saved = await _backupRecorder.stopBackupRecording();
      await WakelockPlus.disable();
      setState(() {
        isLive = false;
        connectionStatus = 'STOPPED';
        if (saved != null) backupFileSaved = saved;
      });
      return;
    }

    await WakelockPlus.enable();
    _rtcEngine.isStereo = isStereo;
    _rtcEngine.playoutDelaySeconds = stabilityBufferSec;

    if (isTransmitterMode) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('studio_tailscale_ip', _ipController.text.trim());

      final path = await _backupRecorder.startBackupRecording();
      setState(() => backupFileSaved = path);

      await _rtcEngine.startTransmitter(
        studioTailscaleIp: _ipController.text.trim(),
        selectedDeviceId: _selectedInputId,
      );
    } else {
      _signalingServer = EmbeddedSignalingServer(
        onStatusChanged: (st) => setState(() => connectionStatus = st),
        onMessageReceived: (msg) async {
          await _rtcEngine.handleIncomingSignaling(msg, (reply) {
            _signalingServer?.sendToField(reply);
          });
        },
      );
      await _signalingServer!.start(port: 8080);
    }

    setState(() => isLive = true);
  }

  @override
  void dispose() {
    _rtcEngine.stopAll();
    _signalingServer?.stop();
    _backupRecorder.dispose();
    _remoteAudioRenderer.dispose();
    _ipController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('RADIOLINK PRO • 4G BROADCAST'),
        backgroundColor: const Color(0xFF1E293B),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Refresh Audio Devices',
            onPressed: _loadDevices,
          ),
        ],
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SegmentedButton<bool>(
              segments: const [
                ButtonSegment(
                  value: true,
                  label: Text('FIELD TRANSMITTER'),
                  icon: Icon(Icons.mic),
                ),
                ButtonSegment(
                  value: false,
                  label: Text('STUDIO RECEIVER'),
                  icon: Icon(Icons.radio),
                ),
              ],
              selected: {isTransmitterMode},
              onSelectionChanged: isLive
                  ? null
                  : (val) => setState(() => isTransmitterMode = val.first),
            ),
            const SizedBox(height: 16),
            _buildTelemetryCard(),
            const SizedBox(height: 16),
            if (isTransmitterMode) _buildTransmitterControls() else _buildReceiverControls(),
            const SizedBox(height: 24),
            SizedBox(
              height: 64,
              child: ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: isLive ? Colors.grey[800] : const Color(0xFFDC2626),
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                ),
                onPressed: _toggleLiveBroadcast,
                icon: Icon(isLive ? Icons.stop_circle : Icons.podcasts, size: 30),
                label: Text(
                  isLive
                      ? (isTransmitterMode ? 'STOP BROADCAST' : 'STOP LISTENING')
                      : (isTransmitterMode ? 'GO LIVE (ON AIR)' : 'START STUDIO LISTENER'),
                  style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                ),
              ),
            ),
            if (backupFileSaved != null) ...[
              const SizedBox(height: 12),
              Text(
                'Local Backup WAV: $backupFileSaved',
                style: const TextStyle(color: Colors.greenAccent, fontSize: 12),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildTelemetryCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  connectionStatus,
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    color: isLive ? Colors.greenAccent : Colors.amber,
                  ),
                ),
                Chip(
                  label: Text(stats.qualityLabel, style: const TextStyle(fontSize: 11)),
                  backgroundColor: Colors.blueGrey[900],
                ),
              ],
            ),
            const Divider(),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                _metricTile('PING (RTT)', '${stats.rttMs.toStringAsFixed(0)} ms'),
                _metricTile('JITTER', '${stats.jitterMs.toStringAsFixed(1)} ms'),
                _metricTile('PKT LOSS', '${stats.packetLossPercent.toStringAsFixed(1)}%'),
                _metricTile('OPUS RATE', '${stats.bitrateKbps} kbps'),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _metricTile(String label, String value) {
    return Column(
      children: [
        Text(label, style: const TextStyle(fontSize: 11, color: Colors.grey)),
        const SizedBox(height: 4),
        Text(value, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
      ],
    );
  }

  Widget _buildTransmitterControls() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Studio Tailscale IP Address', style: TextStyle(fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            TextField(
              controller: _ipController,
              enabled: !isLive,
              decoration: const InputDecoration(
                border: OutlineInputBorder(),
