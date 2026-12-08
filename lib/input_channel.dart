import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'private_file.dart';
import 'runtime.dart' show Json, newId;

const _deadline = Duration(seconds: 2);

// A bounded line from the loopback connection. JSON escapes embedded newlines.
Stream<String> _frames(Socket socket) async* {
  final bytes = BytesBuilder();
  await for (final chunk in socket) {
    for (final byte in chunk) {
      if (byte == 10) {
        yield utf8.decode(bytes.takeBytes());
      } else {
        bytes.addByte(byte);
        if (bytes.length > 512 * 1024) {
          throw const FormatException('Input frame too large');
        }
      }
    }
  }
}

Future<String> _read(StreamIterator<String> frames) async {
  if (!await frames.moveNext().timeout(_deadline)) {
    throw const SocketException('Input channel closed');
  }
  return frames.current;
}

String _proof(String key, String challenge) =>
    Hmac(sha256, ascii.encode(key)).convert(ascii.encode(challenge)).toString();

class InputChannel {
  final ServerSocket _server;
  final File _endpoint;
  final String _key;
  final _connections = <Socket>{};

  InputChannel._(this._server, this._endpoint, this._key);

  static Future<InputChannel> open(
    File endpoint,
    void Function(Json) receive,
  ) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final channel = InputChannel._(server, endpoint, newId());
    final temp = File('${endpoint.path}.${newId()}');
    try {
      endpoint.parent.createSync(recursive: true);
      temp.createSync(exclusive: true);
      if (Platform.isMacOS) {
        restrictPrivateFile(temp);
      } else if (!Platform.isWindows &&
          (await Process.run('/bin/chmod', ['600', temp.path])).exitCode != 0) {
        throw const FileSystemException('Could not restrict input endpoint');
      }
      temp.writeAsStringSync(
        jsonEncode({'port': server.port, 'key': channel._key}),
      );
      temp.renameSync(endpoint.path);
      server.listen((socket) => unawaited(channel._accept(socket, receive)));
      return channel;
    } catch (_) {
      if (temp.existsSync()) temp.deleteSync();
      await server.close();
      rethrow;
    }
  }

  Future<void> _accept(Socket socket, void Function(Json) receive) async {
    if (_connections.length >= 32) {
      socket.destroy();
      return;
    }
    _connections.add(socket);
    final frames = StreamIterator(_frames(socket));
    try {
      final challenge = await _read(frames);
      if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(challenge)) return;
      socket.writeln(_proof(_key, 'server:$challenge'));
      final proof = await _read(frames);
      if (proof != _proof(_key, 'client:$challenge')) return;
      final input = jsonDecode(await _read(frames));
      if (input is! Json) return;
      receive(input);
      socket.writeln('accepted');
      await socket.flush().timeout(_deadline);
    } on Exception {
      // Malformed, withdrawn or stale connections receive no acknowledgment.
    } finally {
      _connections.remove(socket);
      socket.destroy();
      await frames.cancel();
    }
  }

  Future<void> close() async {
    for (final socket in _connections) {
      socket.destroy();
    }
    try {
      if (_endpoint.existsSync()) _endpoint.deleteSync();
    } finally {
      await _server.close();
    }
  }

  static Future<bool> send(File endpoint, Json input) async {
    final address = jsonDecode(endpoint.readAsStringSync()) as Json;
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      address['port'] as int,
      timeout: _deadline,
    );
    final frames = StreamIterator(_frames(socket));
    try {
      final key = address['key'] as String;
      final challenge = newId();
      socket.writeln(challenge);
      if (await _read(frames) != _proof(key, 'server:$challenge')) return false;
      socket.writeln(_proof(key, 'client:$challenge'));
      socket.writeln(jsonEncode(input));
      return await _read(frames) == 'accepted';
    } finally {
      socket.destroy();
      await frames.cancel();
    }
  }
}
