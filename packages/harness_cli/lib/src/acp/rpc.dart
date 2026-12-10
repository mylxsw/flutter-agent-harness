import 'dart:async';
import 'dart:convert';

import 'package:flutter_agent_harness/runtime.dart';

final class RpcError implements Exception {
  const RpcError(this.code, this.message);
  final int code;
  final String message;
}

const invalidParams = -32602;

/// The sink receives one complete JSON-RPC line at a time. Incoming requests
/// run independently so replies and notifications can arrive during a turn.
final class AcpRpc {
  AcpRpc(this.write);

  final void Function(String) write;
  final _requests = <Future<void>>{};
  final _replies = <int, Completer<Json?>>{};
  int _nextId = 0;

  void _send(Json message) =>
      write('${jsonEncode({'jsonrpc': '2.0', ...message})}\n');

  void notify(String method, Json params) =>
      _send({'method': method, 'params': params});

  Future<Json?> request(String method, Json params, Cancellation cancel) async {
    if (cancel.cancelled) return null;
    final id = ++_nextId;
    final reply = _replies[id] = Completer<Json?>();
    final detach = cancel.onCancel(() => _replies.remove(id)?.complete(null));
    try {
      _send({'id': id, 'method': method, 'params': params});
      return await reply.future;
    } finally {
      detach();
      _replies.remove(id);
    }
  }

  void cancelRequests() {
    for (final reply in _replies.values) {
      reply.complete(null);
    }
    _replies.clear();
  }

  Future<void> drain() => Future.wait(_requests.toList());

  void accept(
    String line,
    Future<Json> Function(String method, Json params) dispatch,
    void Function(Object error) report,
  ) {
    final task = _handle(line, dispatch, report);
    _requests.add(task);
    unawaited(task.then((_) => _requests.remove(task)));
  }

  void _error(Object? id, RpcError error) => _send({
    'id': id,
    'error': {'code': error.code, 'message': error.message},
  });

  Future<void> _handle(
    String line,
    Future<Json> Function(String method, Json params) dispatch,
    void Function(Object error) report,
  ) async {
    final Object? decoded;
    try {
      decoded = jsonDecode(line);
    } on FormatException {
      _error(null, const RpcError(-32700, 'Parse error.'));
      return;
    }
    final message = decoded is Json ? decoded : null;
    final id = message?['id'];
    final method = message?['method'];
    final hasId = message?.containsKey('id') == true;
    final validId = id is String || id is int;
    final hasMethod = message?.containsKey('method') == true;
    if (message == null ||
        message['jsonrpc'] != '2.0' ||
        (hasId && !validId) ||
        (hasMethod && method is! String) ||
        (!hasMethod && !hasId)) {
      _error(validId ? id : null, const RpcError(-32600, 'Invalid request.'));
      return;
    }
    if (!hasMethod) {
      // A malformed reply must not leave a permission request hanging.
      final result = message['result'];
      final hasResult = message.containsKey('result');
      final hasError = message.containsKey('error');
      if (!hasResult &&
          !hasError &&
          (id is! int || !_replies.containsKey(id))) {
        _error(id, const RpcError(-32600, 'Invalid request.'));
        return;
      }
      if (id is int) {
        _replies
            .remove(id)
            ?.complete(hasError || result is! Json ? null : result);
      }
      return;
    }
    try {
      final params = message['params'];
      if (message.containsKey('params') && params is! Json) {
        throw const RpcError(invalidParams, 'Expected an object for params.');
      }
      final result = await dispatch(method as String, params as Json? ?? {});
      if (hasId) _send({'id': id, 'result': result});
    } on RpcError catch (error) {
      if (hasId) _error(id, error);
    } catch (error) {
      report(error);
      if (hasId) _error(id, const RpcError(-32603, 'Internal error.'));
    }
  }
}
