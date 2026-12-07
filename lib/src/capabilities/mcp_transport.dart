import 'dart:async';
import 'dart:convert';

import '../../runtime.dart';

const mcpFrameLimit = 128 * 1024;
const mcpTrafficLimit = 256 * 1024;
const mcpProtocols = ['2025-06-18', '2025-03-26', '2024-11-05'];

/// A manager serializes exchanges on each transport. Incoming notifications
/// may arrive between exchanges, including while the host is awaiting consent.
abstract class McpTransport {
  int _nextId = 0, _traffic = 0, _messages = 0;
  Completer<Json>? _reply;
  bool closed = false, dispatched = false;
  int catalogVersion = 0;
  String? protocol;

  void beginExchange() {
    if (closed) throw ToolFailure('mcpDisconnected');
    dispatched = false;
    _traffic = _messages = 0;
  }

  Future<void> send(Json message);
  Future<void> close();

  void disconnect([Object? reason]) {
    closed = true;
    final reply = _reply;
    if (reply != null && !reply.isCompleted) {
      reply.completeError(reason ?? ToolFailure('mcpDisconnected'));
    }
  }

  void receive(Json message, int size) {
    if (message['jsonrpc'] != '2.0') throw ToolFailure('mcpInvalidResponse');
    _traffic += size;
    if (_traffic > mcpTrafficLimit || ++_messages > 128) {
      throw ToolFailure('mcpMessageTooLarge');
    }
    if (message.containsKey('method')) {
      if (message.containsKey('id')) {
        unawaited(
          send({
            'jsonrpc': '2.0',
            'id': message['id'],
            'error': {'code': -32601, 'message': 'Method not supported'},
          }).catchError((Object e) => disconnect(e)),
        );
      } else if (message['method'] == 'notifications/tools/list_changed') {
        catalogVersion++;
      }
      return;
    }
    final reply = _reply;
    if (reply == null || reply.isCompleted || message['id'] != _nextId) {
      throw ToolFailure('mcpInvalidResponse');
    }
    if (message['error'] case final Json error) {
      if (message.containsKey('result') ||
          error['message'] is! String ||
          error['code'] is! int)
        throw ToolFailure('mcpInvalidResponse');
      final code = error['code'] as int;
      // These standard errors reject the request before executing the method.
      // Internal and application errors may follow a partial side effect.
      if (const {-32700, -32600, -32601, -32602}.contains(code)) {
        dispatched = false;
        reply.completeError(ToolFailure('mcpRemoteError', {'rpcCode': code}));
      } else {
        reply.completeError(ToolFailure('mcpRemoteError'));
      }
    } else if (message['result'] is Json) {
      reply.complete(message['result']);
    } else {
      throw ToolFailure('mcpInvalidResponse');
    }
  }

  Future<Json> request(String method, [Json? params]) async {
    if (closed) throw ToolFailure('mcpDisconnected');
    final message = {
      'jsonrpc': '2.0',
      'id': ++_nextId,
      'method': method,
      'params': ?params,
    };
    if (utf8.encode(jsonEncode(message)).length > mcpFrameLimit) {
      throw ToolFailure('mcpMessageTooLarge');
    }
    final reply = _reply = Completer<Json>();
    if (method == 'tools/call') dispatched = true;
    try {
      return (await Future.wait<dynamic>([
            reply.future,
            send(message),
          ], eagerError: true)).first
          as Json;
    } finally {
      _reply = null;
    }
  }

  Future<void> initialize() async {
    final result = await request('initialize', {
      'protocolVersion': mcpProtocols.first,
      'clientInfo': {'name': 'harness', 'version': '0.5.0'},
      'capabilities': {},
    });
    if (!mcpProtocols.contains(result['protocolVersion']) ||
        result['capabilities'] is! Json ||
        result['capabilities']['tools'] is! Json) {
      throw ToolFailure('mcpUnsupportedProtocol');
    }
    protocol = result['protocolVersion'];
    await send({'jsonrpc': '2.0', 'method': 'notifications/initialized'});
  }
}
