import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter_agent_harness/private_file.dart';
import 'package:flutter_agent_harness/runtime.dart'
    show Cancellation, Json, newId;
import 'package:path/path.dart' as p;
import '../version.dart';

const protocolVersion = 1;
const maxRequestBytes = 8 * 1024 * 1024;
const _authHeader = 'x-harness-auth';
const _proofHeader = 'x-harness-proof';
const _window = Duration(minutes: 1);
const detachedDaemonEnvironment = 'HARNESS_DAEMON_DETACHED';
const _startupPollInterval = Duration(milliseconds: 50);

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

typedef _DaemonProbe = ({DaemonConnection connection, Json info});

final class DaemonEndpoint {
  DaemonEndpoint(this.store, {this.build = harnessVersion});
  final String store;

  /// The build this client expects the daemon to run. A daemon keeps the build
  /// it was launched from, so a replaced binary only takes effect once the
  /// process started from the old one is gone.
  final String build;
  static final _localStarts = <String>{};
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

  Future<_DaemonProbe?> _probe(
    Duration timeout,
    Cancellation? cancellation,
  ) async {
    _checkStartupCancellation(cancellation);
    final connection = connect();
    if (connection == null) return null;
    final removeCancel = cancellation?.onCancel(connection.close);
    final Json info;
    try {
      info = await connection.call('daemon.ping').timeout(timeout) as Json;
    } on Exception {
      connection.close();
      _checkStartupCancellation(cancellation);
      return null;
    } finally {
      removeCancel?.call();
    }
    _checkStartupCancellation(cancellation);
    return (connection: connection, info: info);
  }

  Future<DaemonConnection> ensureRunning({
    required bool start,
    Duration startupTimeout = const Duration(minutes: 2),
    Cancellation? cancellation,
  }) async {
    var existing = await _probe(const Duration(seconds: 2), cancellation);
    if (existing != null) {
      if (existing.info['build'] == build) return existing.connection;
      // `harness daemon status` must still see a daemon left by another build.
      if (!start) return existing.connection;
      await _replace(existing, cancellation);
      existing = null;
    }
    _checkStartupCancellation(cancellation);
    if (!start) throw const DaemonError('No running harness daemon.');

    final watch = Stopwatch()..start();
    Duration remaining() => startupTimeout - watch.elapsed;
    Future<_DaemonProbe?> probe() async {
      final budget = remaining();
      if (budget <= Duration.zero) return null;
      const limit = Duration(seconds: 2);
      return _probe(budget < limit ? budget : limit, cancellation);
    }

    try {
      Directory(store).createSync(recursive: true);
      while (remaining() > Duration.zero) {
        _checkStartupCancellation(cancellation);
        if (!_localStarts.contains(store)) {
          final lock = _tryStartLock();
          if (lock != null) {
            _localStarts.add(store);
            try {
              // A client can have published the endpoint since our first probe.
              final running = await probe();
              if (running != null) return _accept(running);
              if (remaining() <= Duration.zero) break;
              return await _launchAndWait(
                probe,
                remaining,
                startupTimeout,
                cancellation,
              );
            } finally {
              try {
                lock.closeSync();
              } finally {
                _localStarts.remove(store);
              }
            }
          }
        }
        final running = await probe();
        if (running != null) return _accept(running);
        final delay = remaining();
        if (delay > Duration.zero) {
          await Future<void>.delayed(
            delay < _startupPollInterval ? delay : _startupPollInterval,
          );
        }
      }
    } on FileSystemException {
      throw const DaemonStartupError(
        'Could not access the daemon store. Check its permissions or pass --store DIR.',
      );
    }
    _checkStartupCancellation(cancellation);
    throw _startupTimedOut(startupTimeout);
  }

  RandomAccessFile? _tryStartLock() {
    final lock = file('daemon.start.lock').openSync(mode: FileMode.append);
    try {
      lock.lockSync(FileLock.exclusive);
      return lock;
    } on FileSystemException {
      lock.closeSync();
      return null;
    }
  }

  /// A daemon that answers during launch must run this build too.
  DaemonConnection _accept(_DaemonProbe found) {
    if (found.info['build'] != build) {
      found.connection.close();
      throw DaemonStartupError(
        'The harness daemon runs build ${found.info['build'] ?? 'unknown'}, '
        'not $build. Run harness daemon stop and retry.',
      );
    }
    return found.connection;
  }

  /// Remove a daemon left running by another build so the next launch starts
  /// this one. A client must not replace a daemon that is executing work.
  Future<void> _replace(_DaemonProbe stale, Cancellation? cancellation) async {
    // Daemons from before the build field cannot prove they are idle. They
    // must still be replaceable, or an upgrade would never take effect.
    if (stale.info['idle'] == false) {
      stale.connection.close();
      throw DaemonError(
        'The harness daemon is running build ${stale.info['build'] ?? 'unknown'}, '
        'not $build. Finish running work, then run harness daemon stop.',
      );
    }
    try {
      await stale.connection
          .call('daemon.stop')
          .timeout(const Duration(seconds: 5));
    } on Exception {
      // A daemon can exit before it answers the stop request.
    } finally {
      stale.connection.close();
    }
    final watch = Stopwatch()..start();
    while (watch.elapsed < const Duration(seconds: 15)) {
      _checkStartupCancellation(cancellation);
      if (!file('daemon.json').existsSync()) return;
      await Future<void>.delayed(_startupPollInterval);
    }
    throw const DaemonStartupError(
      'The previous harness daemon did not stop. Run harness daemon stop and retry.',
    );
  }

  Future<DaemonConnection> _launchAndWait(
    Future<_DaemonProbe?> Function() probe,
    Duration Function() remaining,
    Duration startupTimeout,
    Cancellation? cancellation,
  ) async {
    _checkStartupCancellation(cancellation);
    final script = Platform.script;
    final dart =
        p.basenameWithoutExtension(Platform.resolvedExecutable) == 'dart';
    final Process child;
    try {
      child = await Process.start(
        Platform.resolvedExecutable,
        [if (dart) script.toFilePath(), 'daemon', 'serve', '--store', store],
        environment: {detachedDaemonEnvironment: '1'},
        mode: ProcessStartMode.detachedWithStdio,
      );
    } on ProcessException catch (error) {
      throw DaemonStartupError(
        'Could not launch harness daemon: ${error.message}. Try harness daemon serve --store DIR.',
      );
    }

    // A detached child has no exitCode. EOF on both output pipes tells us
    // when the launcher has gone away, even if Dart hasn't loaded the CLI.
    final exited = Completer<void>();
    var openPipes = 2;
    void pipeClosed() {
      if (--openPipes == 0) exited.complete();
    }

    final stdout = child.stdout.listen(
      null,
      onDone: pipeClosed,
      onError: (Object _) {},
    );
    final stderr = child.stderr.listen(
      null,
      onDone: pipeClosed,
      onError: (Object _) {},
    );
    unawaited(child.stdin.close().then<void>((_) {}, onError: (Object _) {}));
    try {
      while (remaining() > Duration.zero) {
        final connection = await probe();
        if (connection != null) return _accept(connection);
        if (exited.isCompleted) {
          final replacement = await probe();
          if (replacement != null) return _accept(replacement);
          throw const DaemonStartupError(
            'Harness daemon exited before it was ready. Run harness daemon serve --store DIR to see the startup error.',
          );
        }
        final delay = remaining();
        if (delay <= Duration.zero) break;
        await Future.any([
          exited.future,
          Future<void>.delayed(
            delay < _startupPollInterval ? delay : _startupPollInterval,
          ),
        ]);
      }
      _checkStartupCancellation(cancellation);
      throw _startupTimedOut(startupTimeout);
    } finally {
      // A published daemon may already be serving another client. For an
      // unpublished launch, finish cleanup before giving up the startup lock.
      if ((cancellation?.cancelled == true || remaining() <= Duration.zero) &&
          !exited.isCompleted &&
          !_publishedPid(child.pid)) {
        child.kill(ProcessSignal.sigkill);
        try {
          await exited.future.timeout(const Duration(seconds: 1));
        } on TimeoutException {
          // Keep cancellation and timeout bounded.
        }
      }
      await stdout.cancel();
      await stderr.cancel();
    }
  }

  bool _publishedPid(int pid) {
    try {
      return int.tryParse(file('daemon.pid').readAsStringSync().trim()) == pid;
    } on FileSystemException {
      return false;
    }
  }

  void _checkStartupCancellation(Cancellation? cancellation) {
    if (cancellation?.cancelled == true) {
      throw const DaemonError('Interrupted.');
    }
  }

  DaemonStartupError _startupTimedOut(Duration timeout) => DaemonStartupError(
    'Harness daemon did not become ready within ${timeout.inSeconds} seconds. '
    'Check harness daemon status --store DIR or try harness daemon serve --store DIR.',
  );
}

final class DaemonError implements Exception {
  const DaemonError(this.message, [this.code = -32000]);
  final String message;
  final int code;
  @override
  String toString() => message;
}

final class DaemonStartupError extends DaemonError {
  const DaemonStartupError(super.message);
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
  RandomAccessFile? _shutdownLock;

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

  /// Keep a new CLI launch waiting until this process releases the store.
  bool claimIdleShutdown() {
    try {
      return (_shutdownLock = _endpoint._tryStartLock()) != null;
    } on FileSystemException {
      return false;
    }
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
        try {
          _lock.closeSync();
        } finally {
          _shutdownLock?.closeSync();
        }
      }
    }
  }
}
