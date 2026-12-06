import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../command.dart';
import '../../runtime.dart';

const _protocol = '2025-06-18';
const _maxFrame = 128 * 1024;
const _maxTraffic = 256 * 1024;
const _maxMessages = 128;

class StdioMcp {
  final Process _process;
  final StreamIterator<Json> _messages;
  final StreamSubscription<List<int>> _stderr;
  final DateTime _expires;
  final Cancellation _cancel;
  final int? _group;
  int _requestId = 0;
  bool dispatched = false;

  StdioMcp._(this._process, this._expires, this._cancel, this._group)
    : _messages = StreamIterator(_frames(_process.stdout)),
      _stderr = _process.stderr.listen((_) {}, onError: (Object _) {}) {
    // Errors on the sink are also delivered by flush. Consume done even if
    // cancellation or malformed stdout ends the exchange first.
    unawaited(_process.stdin.done.then<void>((_) {}, onError: (Object _) {}));
  }

  static Future<T> connect<T>(
    String executable,
    List<String> args,
    String cwd,
    Map<String, String> environment,
    ToolContext context,
    Future<T> Function(StdioMcp) exchange,
  ) async {
    final expires = DateTime.now().add(
      Duration(
        milliseconds: (context.effectiveTimeoutMs ?? 5000).clamp(0, 5000),
      ),
    );
    if (context.cancellation.cancelled) throw ToolFailure('cancelled');
    StdioMcp? client;
    try {
      final windows = Platform.isWindows;
      final process = await Process.start(
        executable,
        args,
        workingDirectory: cwd,
        environment: environment,
        includeParentEnvironment: false,
        mode: windows
            ? ProcessStartMode.normal
            : ProcessStartMode.detachedWithStdio,
      );
      int? group;
      if (!windows) {
        try {
          group = processGroup(process.pid);
        } on ProcessException {
          // Still retain the process handle for cleanup if ps is unavailable.
        }
      }
      client = StdioMcp._(process, expires, context.cancellation, group);
      final init = await client.request('initialize', {
        'protocolVersion': _protocol,
        'capabilities': {},
        'clientInfo': {'name': 'harness', 'version': '1.0.0'},
      });
      if (init['protocolVersion'] != _protocol ||
          init['capabilities'] is! Json ||
          init['capabilities']['tools'] is! Json) {
        throw ToolFailure('mcpUnsupportedProtocol');
      }
      await client._send({'method': 'notifications/initialized'});
      return await exchange(client);
    } on ToolFailure {
      if (client?.dispatched == true) {
        throw const EffectOutcomeUnknown('mcpOutcomeUnknown');
      }
      rethrow;
    } catch (_) {
      if (client?.dispatched == true) {
        throw const EffectOutcomeUnknown('mcpOutcomeUnknown');
      }
      throw ToolFailure('mcpUnavailable');
    } finally {
      await client?._close();
    }
  }

  Future<T> _within<T>(Future<T> pending) =>
      Future.any<T>([
        pending,
        _cancel.signal.then<T>((_) => throw ToolFailure('cancelled')),
      ]).timeout(
        _expires.difference(DateTime.now()),
        onTimeout: () => throw ToolFailure('mcpTimeout'),
      );

  void _check() {
    if (_cancel.cancelled) throw ToolFailure('cancelled');
    if (!DateTime.now().isBefore(_expires)) throw ToolFailure('mcpTimeout');
  }

  Future<void> _send(Json message) async {
    _check();
    final line = utf8.encode(jsonEncode({'jsonrpc': '2.0', ...message}));
    if (line.length > _maxFrame) throw ToolFailure('mcpMessageTooLarge');
    if (message['method'] == 'tools/call') dispatched = true;
    _process.stdin.add([...line, 10]);
    await _within(_process.stdin.flush());
  }

  Future<Json> request(String method, [Json? params]) async {
    final id = ++_requestId;
    await _send({
      'id': id,
      'method': method,
      if (params != null) 'params': params,
    });
    while (await _within(_messages.moveNext())) {
      final response = _messages.current;
      if (response['jsonrpc'] != '2.0') break;
      if (response['method'] is String) {
        if (response.containsKey('id')) {
          // Do not service server-initiated sampling, roots or other calls.
          await _send({
            'id': response['id'],
            'error': {'code': -32601, 'message': 'Method not supported'},
          });
        }
        if (response['method'] == 'notifications/tools/list_changed') {
          throw ToolFailure('mcpCatalogChanged');
        }
        continue;
      }
      if (response['id'] != id) break;
      if (response['error'] is Json) throw ToolFailure('mcpRemoteError');
      if (response['result'] is Json) return response['result'] as Json;
      break;
    }
    throw ToolFailure('mcpInvalidResponse');
  }

  Future<void> _close() async {
    unawaited(
      _process.stdin.close().then<void>((_) {}, onError: (Object _) {}),
    );
    try {
      if (_group == _process.pid && _group != null) {
        await terminateGroup(_group);
      } else if (Platform.isWindows &&
          Platform.environment['SystemRoot'] != null) {
        final systemRoot = Platform.environment['SystemRoot']!;
        await Process.run('$systemRoot\\System32\\taskkill.exe', [
          '/PID',
          '${_process.pid}',
          '/T',
          '/F',
        ]).timeout(const Duration(seconds: 2));
      }
    } catch (_) {
      // Fall back to signalling the process handle below.
    } finally {
      _process.kill(
        Platform.isWindows ? ProcessSignal.sigterm : ProcessSignal.sigkill,
      );
      await _messages.cancel();
      await _stderr.cancel();
    }
  }
}

Stream<Json> _frames(Stream<List<int>> bytes) async* {
  var total = 0, messages = 0;
  final line = <int>[];
  await for (final chunk in bytes) {
    total += chunk.length;
    if (total > _maxTraffic) throw ToolFailure('mcpMessageTooLarge');
    for (final byte in chunk) {
      if (byte == 10) {
        if (++messages > _maxMessages) throw ToolFailure('mcpMessageTooLarge');
        final Object? decoded;
        try {
          decoded = jsonDecode(utf8.decode(line));
        } on FormatException {
          throw ToolFailure('mcpInvalidResponse');
        }
        if (decoded is! Json) throw ToolFailure('mcpInvalidResponse');
        yield decoded;
        line.clear();
      } else {
        if (line.length == _maxFrame) throw ToolFailure('mcpMessageTooLarge');
        line.add(byte);
      }
    }
  }
  if (line.isNotEmpty) throw ToolFailure('mcpInvalidResponse');
}
