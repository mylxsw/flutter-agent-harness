import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../external_agent.dart';
import '../policy_host.dart' show digest;
import '../runtime.dart' show Json, newId;
import '../session.dart' show SessionBusy;
import '../src/graph_files.dart';
import 'storage.dart';

/// ACP v1 JSON-RPC over stdio. Each dispatch owns one session and prompt.
/// Broken stdio sessions require intervention. The prompt is never replayed.
final class AcpAgentAdapter extends ExternalAgentAdapter {
  AcpAgentAdapter({
    required Directory directory,
    required this.executable,
    List<String> arguments = const [],
    Map<String, String>? environment,
    this.handshakeTimeout = const Duration(seconds: 15),
  }) : _directory = privateDirectory(directory),
       arguments = List.unmodifiable(arguments),
       _environment = environment == null
           ? null
           : Map.unmodifiable(environment) {
    if (handshakeTimeout <= Duration.zero) {
      throw ArgumentError('ACP handshake timeout must be positive');
    }
  }

  final Directory _directory;
  final String executable;
  final List<String> arguments;
  final Map<String, String>? _environment;
  final Duration handshakeTimeout;
  final _live = <String, _AcpTurn>{};

  @override
  ExternalAgentCapabilities get capabilities => const ExternalAgentCapabilities(
    ExternalAgentMode.hybrid,
    approvals: true,
  );

  @override
  Future<ExternalReceipt> dispatch(ExternalDispatch request) async {
    final receipt = _receipt(request.key);
    final file = _file(receipt);
    final fingerprint = digest({
      'argv': [executable, ...arguments],
      'workspace': request.workspace,
      'prompt': request.prompt,
    });
    final int lock;
    try {
      lock = lockGraphDirectory(_directory.path)!;
    } on SessionBusy {
      throw const ExternalDispatchContended();
    }
    try {
      final old = readExternalJson(file);
      if (old != null) {
        if (old['digest'] != null && old['digest'] != fingerprint) {
          throw StateError('ACP dispatch key conflicts with existing input');
        }
        return receipt;
      }
      final turn = _AcpTurn(file, fingerprint);
      turn.save();
      _live[receipt.id] = turn;
      unawaited(_run(receipt, request, turn));
    } finally {
      closeGraphLock(lock);
    }
    return receipt;
  }

  @override
  Future<ExternalReceipt?> recover(String key) async {
    final receipt = _receipt(key);
    return _file(receipt).existsSync() ? receipt : null;
  }

  @override
  Future<ExternalObservation> poll(ExternalReceipt receipt) async {
    if (_live[receipt.id] case final turn?) return turn.observation;
    final record = readExternalJson(_file(receipt));
    if (record == null) {
      return const ExternalObservation(
        TaskState.waitingInput,
        data: {'reason': 'receiptUnknown'},
      );
    }
    final previous = ExternalObservation.fromJson(
      record['observation'] as Json,
    );
    if (previous.state.terminal) return previous;
    return ExternalObservation(
      TaskState.waitingInput,
      data: {
        if (previous.data['sessionId'] case final String id) 'sessionId': id,
        'reason': 'acpTransportLost',
      },
    );
  }

  @override
  Stream<void>? changes(ExternalReceipt receipt) =>
      _live[receipt.id]?.updates.stream;

  @override
  Future<void> answerApproval(
    ExternalReceipt receipt,
    String requestId,
    String? optionId,
  ) async {
    final turn = _live[receipt.id];
    final permission = turn?.permissions[requestId];
    if (turn == null || permission == null || turn.ended) {
      throw StateError('ACP permission request is no longer pending');
    }
    final options = permission.params['options'] as List;
    if (optionId != null &&
        !options.any(
          (option) => option is Json && option['optionId'] == optionId,
        )) {
      throw ArgumentError('Unknown ACP permission option');
    }
    turn.answer(requestId, optionId);
    turn.publish(durable: true);
  }

  @override
  Future<void> cancel(String key, ExternalReceipt? receipt) async {
    final target = _receipt(key);
    if (_live[target.id] case final turn?) {
      if (turn.ended) return;
      turn.state = TaskState.cancelled;
      turn.publish(durable: true);
      if (turn.sessionId case final session?) {
        turn.send({
          'method': 'session/cancel',
          'params': {'sessionId': session},
        });
      }
      for (final id in turn.permissions.keys.toList()) {
        turn.answer(id, null);
      }
      await turn.stop(grace: const Duration(milliseconds: 250));
      return;
    }

    final lock = lockGraphDirectory(_directory.path)!;
    try {
      final file = _file(target);
      final record = readExternalJson(file);
      if (record != null &&
          ExternalObservation.fromJson(
            record['observation'] as Json,
          ).state.terminal) {
        return;
      }
      writeExternalJson(file, {
        ...?record,
        'observation': const ExternalObservation(TaskState.cancelled).toJson(),
      });
    } finally {
      closeGraphLock(lock);
    }
  }

  Future<void> _run(
    ExternalReceipt receipt,
    ExternalDispatch request,
    _AcpTurn turn,
  ) async {
    try {
      final process = await Process.start(
        executable,
        arguments,
        workingDirectory: request.workspace,
        environment: _environment,
        includeParentEnvironment: _environment == null,
      );
      turn.connect(process);
      if (turn.ended) return;
      final init = await turn
          .call('initialize', {
            'protocolVersion': 1,
            'clientCapabilities': <String, dynamic>{},
            'clientInfo': {'name': 'harness', 'version': '1.0.0'},
          })
          .timeout(handshakeTimeout);
      if (init['protocolVersion'] != 1) {
        throw const FormatException('Unsupported ACP protocol version');
      }
      final session = await turn
          .call('session/new', {
            'cwd': Directory(request.workspace).absolute.path,
            'mcpServers': [],
          })
          .timeout(handshakeTimeout);
      if (turn.ended) return;
      turn.sessionId = session['sessionId'] as String;
      turn.publish(durable: true);
      final result = await turn.call('session/prompt', {
        'sessionId': turn.sessionId,
        'prompt': [
          {'type': 'text', 'text': request.prompt},
        ],
      });
      if (turn.ended) return;
      turn.stopReason = result['stopReason'] as String?;
      turn.state = switch (turn.stopReason) {
        'end_turn' => TaskState.succeeded,
        'cancelled' => TaskState.cancelled,
        _ => TaskState.failed,
      };
      turn.publish(durable: true);
    } catch (_) {
      if (!turn.ended) {
        turn.state = TaskState.failed;
        turn.stopReason = 'transportOrProtocolError';
        turn.publish(durable: true);
      }
    } finally {
      await turn.stop();
      _live.remove(receipt.id);
    }
  }

  ExternalReceipt _receipt(String key) =>
      ExternalReceipt(externalKey('acp', key));

  File _file(ExternalReceipt receipt) {
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(receipt.id)) {
      throw ArgumentError('Invalid ACP receipt');
    }
    return File(p.join(_directory.path, '${receipt.id}.json'));
  }
}

typedef _Permission = ({Object id, Json params});

final class _AcpTurn {
  _AcpTurn(this.file, this.fingerprint);

  final File file;
  final String fingerprint;
  final updates = StreamController<void>.broadcast();
  final permissions = <String, _Permission>{};
  final _pending = <int, Completer<Json>>{};
  final _answer = StringBuffer();
  Process? _process;
  StreamSubscription<String>? _stdout;
  Future<void>? _stopped;
  int _revision = 0, _request = 0;
  String? sessionId, stopReason;
  TaskState state = TaskState.running;
  bool get ended => state.terminal;

  ExternalObservation get observation => ExternalObservation(
    !ended && permissions.isNotEmpty ? TaskState.waitingApproval : state,
    progress: '$_revision',
    intervention: permissions.isEmpty
        ? null
        : digest({'requests': permissions.keys.toList()}),
    data: {
      if (sessionId != null) 'sessionId': sessionId,
      if (_answer.isNotEmpty) 'answer': _answer.toString(),
      if (stopReason != null) 'stopReason': stopReason,
      if (permissions.isNotEmpty && !ended)
        'approvals': [
          for (final entry in permissions.entries)
            {...entry.value.params, 'requestId': entry.key},
        ],
    },
  );

  void save() => writeExternalJson(file, {
    'digest': fingerprint,
    'observation': observation.toJson(),
  });

  void publish({bool durable = false}) {
    _revision++;
    if (durable) save();
    if (!updates.isClosed) updates.add(null);
  }

  void connect(Process process) {
    _process = process;
    process.stdin.done.ignore();
    process.stderr.drain<void>().ignore();
    _stdout = process.stdout
        .transform(const Utf8Decoder())
        .transform(const LineSplitter())
        .listen(
          (line) {
            try {
              _handle(jsonDecode(line) as Json);
            } catch (_) {
              _connectionLost();
            }
          },
          onError: (Object _) => _connectionLost(),
          onDone: _connectionLost,
        );
    if (_stopped != null) {
      // Cancellation may have completed while Process.start was pending.
      _stopped = null;
    }
  }

  void _connectionLost() {
    for (final pending in _pending.values) {
      pending.completeError(const FormatException('ACP transport closed'));
    }
    _pending.clear();
  }

  void send(Json message) =>
      _process!.stdin.writeln(jsonEncode({'jsonrpc': '2.0', ...message}));

  Future<Json> call(String method, Json params) async {
    if (ended) throw StateError('ACP turn ended');
    final id = ++_request;
    final pending = Completer<Json>();
    _pending[id] = pending;
    try {
      send({'id': id, 'method': method, 'params': params});
      return await pending.future;
    } finally {
      _pending.remove(id);
    }
  }

  void _handle(Json row) {
    if (ended || row['jsonrpc'] != '2.0') return;
    final id = row['id'];
    final method = row['method'];
    if (method == null) {
      final pending = _pending.remove(id);
      if (pending == null) return;
      if (row['result'] case final Json result) {
        pending.complete(result);
      } else {
        pending.completeError(const FormatException('ACP request failed'));
      }
      return;
    }
    final params = row['params'] as Json? ?? const {};
    final ownSession = sessionId != null && params['sessionId'] == sessionId;
    if (id == null && ownSession && method == 'session/update') {
      final update = params['update'] as Json;
      if (update case {
        'sessionUpdate': 'agent_message_chunk',
        'content': {'type': 'text', 'text': final String text},
      }) {
        if (_answer.length + text.length <= 256 * 1024) _answer.write(text);
      }
      publish();
    } else if (id != null &&
        ownSession &&
        method == 'session/request_permission') {
      if (params['options'] is! List || params['toolCall'] is! Json) {
        throw const FormatException('Invalid ACP permission request');
      }
      if ((id is! String && id is! int) ||
          permissions.values.any((permission) => permission.id == id)) {
        throw const FormatException('Duplicate ACP permission request');
      }
      permissions[newId()] = (id: id, params: params);
      publish(durable: true);
    } else if (id != null) {
      send({
        'id': id,
        'error': {'code': -32601, 'message': 'Unsupported request'},
      });
    }
  }

  void answer(String requestId, String? optionId) {
    final permission = permissions.remove(requestId)!;
    send({
      'id': permission.id,
      'result': {
        'outcome': {
          if (optionId == null)
            'outcome': 'cancelled'
          else ...{
            'outcome': 'selected',
            'optionId': optionId,
          },
        },
      },
    });
  }

  Future<void> stop({Duration grace = Duration.zero}) =>
      _stopped ??= _close(grace);

  Future<void> _close(Duration grace) async {
    _connectionLost();
    if (_process case final process?) {
      if (grace > Duration.zero) {
        try {
          await process.exitCode.timeout(grace);
        } on TimeoutException {
          // Give the agent a chance to process the cancellation notification.
        }
      }
      process.stdin.close().ignore();
      try {
        await process.exitCode.timeout(const Duration(milliseconds: 500));
      } on TimeoutException {
        process.kill(ProcessSignal.sigkill);
        await process.exitCode;
      }
      await _stdout?.cancel();
    }
    unawaited(updates.close());
  }
}
