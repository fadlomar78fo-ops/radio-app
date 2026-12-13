import 'dart:convert';
import 'dart:io';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_web_socket/shelf_web_socket.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

class EmbeddedSignalingServer {
  HttpServer? _server;
  WebSocketChannel? _fieldClient;
  final Function(Map<String, dynamic> message) onMessageReceived;
  final Function(String status) onStatusChanged;

  EmbeddedSignalingServer({
    required this.onMessageReceived,
    required this.onStatusChanged,
  });

  Future<void> start({int port = 8080}) async {
    try {
      final handler = webSocketHandler((WebSocketChannel webSocket) {
        _fieldClient = webSocket;
        onStatusChanged('Field Transmitter Connected via Signaling');

        webSocket.stream.listen(
          (message) {
            final data = jsonDecode(message as String) as Map<String, dynamic>;
            onMessageReceived(data);
          },
          onDone: () {
            _fieldClient = null;
            onStatusChanged('Field Transmitter Disconnected - Waiting...');
          },
          onError: (err) {
            onStatusChanged('Signaling Error: $err');
          },
        );
      });

      _server = await shelf_io.serve(handler, InternetAddress.anyIPv4, port);
      onStatusChanged('Studio Listening on Port $port (Tailscale Ready)');
    } catch (e) {
      onStatusChanged('Failed to start server: $e');
    }
  }

  void sendToField(Map<String, dynamic> data) {
    if (_fieldClient != null) {
      _fieldClient!.sink.add(jsonEncode(data));
    }
  }

  Future<void> stop() async {
    await _fieldClient?.sink.close();
    await _server?.close(force: true);
    _server = null;
  }
}
