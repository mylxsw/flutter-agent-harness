import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter_agent_harness/private_file.dart';
import 'package:flutter_agent_harness/runtime.dart' show Json, newId;
import 'package:path/path.dart' as p;

const protocolVersion = 1;
const maxRequestBytes = 8 * 1024 * 1024;
const _authHeader = 'x-harness-auth';
const _proofHeader = 'x-harness-proof';
const _window = Duration(minutes: 1);

String _mac(String key, String message) =>
    Hmac(sha256, utf8.encode(key)).convert(utf8.encode(message)).toString();

String _message(String challenge, String method, Uri uri, List<int> body) =>
    '$challenge\n$method\n${uri.path}?\n${uri.query}\n${sha256.convert(body)}';

bool _equal(String? actual, String expected) {
  if (actual == null || actual.length != expected.length) return false;
  var different = 0;
  for (var i = 0; i < expected.length; i++) {
    different |= actual.codeUnitAt(i) ^ expected.codeUnitAt(i);
  }
  return different == 0;
}

final class DaemonEndpoint {
  DaemonEndpoint(this.store);
  final String store;
  File file(String name) => File(p.join(store, name));

  DaemonConnection? connect() {
    try {
      final descriptor =
          jsonDecode(file('daemon.json').readAsStringSync()) as Json;
      if (descriptor['version'] != protocolVersion) return null;
      final key = file('daemon.token').readAsStringSync();
      if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(key)) return null;
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 2)
        ..findProxy = (_) => 'DIRECT';
      final port = Platform.isWindows ? descriptor['port'] as int : 80;
      if (!Platform.isWindows) {
        final unix = InternetAddress(
          descriptor['socket'] as String,
          type: InternetAddressType.unix,
        );
        client.connectionFactory = (_, _, _) => Socket.startConnect(unix, 0);
      }
      return DaemonConnection(client, port, key);
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }

  Future<DaemonConnection> ensureRunning({required bool start}) async {
    Future<DaemonConnection?> probe() async {
      final connection = connect();
      if (connection == null) return null;
      try {
        await connection
            .call('daemon.ping')
            .timeout(const Duration(seconds: 2));
        return connection;
      } on Exception {
        connection.close();
        return null;
      }
    }

    final existing = await probe();
    if (existing != null) return existing;
    if (!start) throw const DaemonError('No running harness daemon.');
    final script = Platform.script;
    final dart =
        p.basenameWithoutExtension(Platform.resolvedExecutable) == 'dart';
    await Process.start(Platform.resolvedExecutable, [
      if (dart) script.toFilePath(),
      'daemon',
      'serve',
      '--store',
      store,
    ], mode: ProcessStartMode.detached);
    final wait = Stopwatch()..start();
    while (wait.elapsed < const Duration(seconds: 20)) {
      final connection = await probe();
      if (connection != null) return connection;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    throw const DaemonError(
      'Could not start harness daemon. Try harness daemon serve --store DIR.',
    );
  }
}

final class DaemonError implements Exception {
  const DaemonError(this.message, [this.code = -32000]);
  final String message;
  final int code;
  @override
  String toString() => message;
}

final class DaemonConnection {
  DaemonConnection(this._http, this._port, this._key);
  final HttpClient _http;
  final int _port;
  final String _key;

  Future<HttpClientResponse> _request(
    String method,
    String path, {
    Map<String, String>? query,
    List<int> body = const [],
  }) async {
    final uri = Uri.http('127.0.0.1:$_port', path, query);
    final request = await _http.openUrl(method, uri);
    final challenge = '${DateTime.now().millisecondsSinceEpoch}.${newId()}';
    request
      ..followRedirects = false
      ..headers.set(
        _authHeader,
        '$challenge.${_mac(_key, _message(challenge, method, uri, body))}',
      );
    if (body.isNotEmpty) {
      request.headers.contentType = ContentType.json;
      request.contentLength = body.length;
      request.add(body);
    }
    final response = await request.close();
    if (!_equal(
      response.headers.value(_proofHeader),
      _mac(_key, 'response\n$challenge'),
    )) {
      await response.listen(null).cancel();
      throw const DaemonError('Could not authenticate the harness daemon.');
    }
    return response;
  }

  Future<dynamic> call(String method, [Json params = const {}]) async {
    final id = newId();
    final body = utf8.encode(
      jsonEncode({
        'jsonrpc': '2.0',
        'method': method,
        'params': params,
        'id': id,
      }),
    );
    if (body.length > maxRequestBytes) {
      throw const DaemonError('Daemon request exceeds the size limit.');
    }
    final response = await _request('POST', '/rpc', body: body);
    final message =
        jsonDecode(await utf8.decoder.bind(response).join()) as Json;
    if (message['jsonrpc'] != '2.0' || message['id'] != id) {
      throw const DaemonError('Unexpected daemon response.');
    }
    if (message['error'] case {
      'message': final String error,
      'code': final int code,
    }) {
      throw DaemonError(error, code);
    }
    return message['result'];
  }

  Stream<Json> events(Map<String, String> query) async* {
    final response = await _request('GET', '/events', query: query);
    if (response.statusCode != HttpStatus.ok) {
      await response.drain<void>();
      throw const DaemonError('Could not attach to the daemon stream.');
    }
    await for (final line
        in response.transform(utf8.decoder).transform(const LineSplitter())) {
      if (line.startsWith('data: '))
        yield jsonDecode(line.substring(6)) as Json;
    }
  }

  void close() => _http.close(force: true);
}

/// Owns daemon discovery metadata and the exclusive per-store process lock.
final class DaemonListener {
  DaemonListener._(
    this.server,
    this._endpoint,
    this._lock,
    this._socketDir,
    this._key,
  );
  final HttpServer server;
  final DaemonEndpoint _endpoint;
  final RandomAccessFile _lock;
  final Directory? _socketDir;
  final String _key;
  final _nonces = <String, int>{};

  static Future<DaemonListener?> bind(String store) async {
    final endpoint = DaemonEndpoint(store);
    Directory(store).createSync(recursive: true);
    final lock = endpoint.file('daemon.lock').openSync(mode: FileMode.append);
    try {
      lock.lockSync(FileLock.exclusive);
    } on FileSystemException {
      lock.closeSync();
      return null;
    }
    Directory? socketDir;
    HttpServer? server;
    try {
      String? socket;
      if (!Platform.isWindows) {
        socketDir = Directory('/tmp').createTempSync('harnessd-');
        _chmod(socketDir.path, '700');
        socket = p.join(socketDir.path, 'socket');
      }
      final address = socket == null
          ? InternetAddress.loopbackIPv4
          : InternetAddress(socket, type: InternetAddressType.unix);
      server = await HttpServer.bind(address, 0);
      server.autoCompress = false;
      if (socket != null) _chmod(socket, '600');
      final key = '${newId()}${newId()}';
      _publish(endpoint.file('daemon.token'), key);
      _publish(endpoint.file('daemon.pid'), '$pid\n');
      _publish(
        endpoint.file('daemon.json'),
        jsonEncode({
          'version': protocolVersion,
          'pid': pid,
          if (socket != null) 'socket': socket else 'port': server.port,
        }),
      );
      return DaemonListener._(server, endpoint, lock, socketDir, key);
    } catch (_) {
      await server?.close(force: true);
      try {
        socketDir?.deleteSync(recursive: true);
      } finally {
        lock.closeSync();
      }
      rethrow;
    }
  }

  static void _chmod(String path, String mode) {
    if (Process.runSync('/bin/chmod', [mode, path]).exitCode != 0) {
      throw const DaemonError('Could not secure the daemon socket.');
    }
  }

  static void _publish(File file, String contents) {
    final temp = File('${file.path}.${newId()}')..createSync(exclusive: true);
    try {
      restrictPrivateFile(temp);
      temp.writeAsStringSync(contents, flush: true);
      temp.renameSync(file.path);
    } finally {
      if (temp.existsSync()) temp.deleteSync();
    }
  }

  bool authenticate(HttpRequest request, List<int> body) {
    final header = request.headers[_authHeader];
    final parts = header?.length == 1
        ? header!.single.split('.')
        : const <String>[];
    if (parts.length != 3 || !RegExp(r'^[a-f0-9]{32}$').hasMatch(parts[1]))
      return false;
    final timestamp = int.tryParse(parts[0]);
    final now = DateTime.now().millisecondsSinceEpoch;
    if (timestamp == null || (now - timestamp).abs() > _window.inMilliseconds)
      return false;
    final challenge = '${parts[0]}.${parts[1]}';
    if (!_equal(
      parts[2],
      _mac(_key, _message(challenge, request.method, request.uri, body)),
    )) {
      return false;
    }
    _nonces.removeWhere((_, expires) => expires < now);
    if (_nonces.containsKey(parts[1])) return false;
    _nonces[parts[1]] = max(now, timestamp) + _window.inMilliseconds;
    request.response.headers.set(
      _proofHeader,
      _mac(_key, 'response\n$challenge'),
    );
    return true;
  }

  Future<void> close() async {
    try {
      await server.close(force: true);
      for (final name in ['daemon.json', 'daemon.pid', 'daemon.token']) {
        final file = _endpoint.file(name);
        if (file.existsSync()) file.deleteSync();
      }
    } finally {
      try {
        _socketDir?.deleteSync(recursive: true);
      } finally {
        _lock.closeSync();
      }
    }
  }
}
