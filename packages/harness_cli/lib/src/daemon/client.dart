import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/runtime.dart'
    show Cancellation, Json, newId;
import 'package:path/path.dart' as p;
import '../version.dart';

import '../app/config.dart';
import '../app/exec_command.dart';
import '../app/host.dart';
import '../app/paths.dart';
import '../app/remote_session.dart';
import '../app/workspace_info.dart';
import 'server.dart';
import 'transport.dart';

ConnectSession daemonSessions(Settings config) =>
    (id, onEvent, onDisconnect) => _ConnectedFeed(
      DaemonEndpoint(canonicalStorePath(config.store)),
      {'sessionId': id},
      onEvent,
      onDisconnect,
    );

Future<int> daemonCommand(
  HarnessHost host,
  Map<String, String> flags,
  List<String> args,
) async {
  final paths = UserPaths(host.os, host.cwd.path, host.environment, flags);
  final store = canonicalStorePath(
    flags.containsKey('--store')
        ? Directory(paths.store())
        : Settings(host, flags).store,
  );
  switch (args.join(' ')) {
    case 'serve':
      await serveDaemon(store, host);
      return 0;
    case 'status' || 'stop':
      final connection = await DaemonEndpoint(
        store,
      ).ensureRunning(start: false);
      try {
        final stopping = args.single == 'stop';
        final result =
            await connection.call(stopping ? 'daemon.stop' : 'daemon.ping')
                as Json;
        host.terminal.write(
          stopping
              ? 'Harness daemon stopping.\n'
              : 'Harness daemon running (PID ${result['pid']}, '
                    'build ${result['build'] ?? 'unknown'}).\n',
        );
        if (!stopping && result['build'] != harnessVersion) {
          host.terminal.write(
            'Run harness daemon stop to replace the older daemon.\n',
          );
        }
        return 0;
      } finally {
        connection.close();
      }
    default:
      throw const FormatException('Use harness daemon serve, status or stop.');
  }
}

Future<int> runTaskCommand(
  HarnessHost host,
  Map<String, String> flags,
  List<String> args,
) async {
  final owner = flags['--session'];
  final params = switch (args) {
    ['list'] => <String, dynamic>{},
    ['status' || 'cancel', final id] => {'taskId': id},
    ['approve', final id, final request, ...final options]
        when options.length <= 1 =>
      {'taskId': id, 'requestId': request, 'optionId': options.singleOrNull},
    ['merge', final id, final tree] => {'taskId': id, 'reviewedTree': tree},
    _ => throw const FormatException(
      'Use tasks list, status ID, cancel ID, approve ID REQUEST [OPTION] or merge ID REVIEWED_TREE.',
    ),
  };
  if (owner == null || owner.isEmpty) {
    throw const FormatException('Task commands require --session ID.');
  }
  final config = Settings(host, flags);
  final connection = await DaemonEndpoint(
    canonicalStorePath(config.store),
  ).ensureRunning(start: true);
  try {
    final result = await connection.call('task.${args.first}', {
      'sessionId': owner,
      ...params,
    });
    host.terminal.write('${jsonEncode(result)}\n');
    return 0;
  } finally {
    connection.close();
  }
}

Future<int> runScheduleCommand(
  HarnessHost host,
  Map<String, String> flags,
  List<String> args,
  List<String> images,
) async {
  if (args.firstOrNull == 'add') {
    const supported = {
      '--workspace',
      '--store',
      '--config',
      '--model',
      '--profile',
      '--every',
      '--max-runs',
      '--json',
    };
    final unsupported = [
      ...flags.keys.where((flag) => !supported.contains(flag)),
      if (images.isNotEmpty) '--image',
    ];
    if (unsupported.isNotEmpty) {
      throw FormatException(
        'Unsupported schedule add option: ${unsupported.join(', ')}.',
      );
    }
  }
  final config = Settings(host, flags);
  final params = switch (args) {
    ['list'] => <String, dynamic>{},
    ['pause' || 'delete', final id] => {'scheduleId': id},
    ['add', final first, ...final rest] => {
      'prompt': [first, ...rest].join(' '),
      'workspace': commandWorkspace(config).path,
      'config': config.file.path,
      'everySeconds': int.parse(flags['--every'] ?? ''),
      'maxRuns': int.parse(flags['--max-runs'] ?? ''),
      'model': flags['--model'],
      'profile': flags['--profile'],
    },
    _ => throw const FormatException(
      'Use schedule list, add --every SECONDS --max-runs N PROMPT, pause ID or delete ID.',
    ),
  };
  final connection = await DaemonEndpoint(
    canonicalStorePath(config.store),
  ).ensureRunning(start: true);
  try {
    final result = await connection.call('schedule.${args.first}', params);
    host.terminal.write('${jsonEncode(result)}\n');
    return 0;
  } finally {
    connection.close();
  }
}

Future<int> runDaemonExec(
  HarnessHost host,
  Map<String, String> flags,
  List<String> words,
  List<String> images,
) async {
  final terminal = host.terminal;
  final cancellation = Cancellation();
  final signals = terminal.interruptEvents.listen((_) => cancellation.cancel());
  Settings? config;
  _ConnectedFeed? stream;
  void Function()? removeCancel;
  try {
    config = Settings(host, flags);
    validateExecOptions(config);
    final values = words.isEmpty
        ? [await readExecInput(terminal, cancellation)]
        : words;
    if (cancellation.cancelled) {
      return execFailure(terminal, flags, 3, 'Interrupted.');
    }
    requireExecPrompt(values.join(' '));
    final endpoint = DaemonEndpoint(canonicalStorePath(config.store));
    final id = newId();
    final connection = stream = _ConnectedFeed(
      endpoint,
      {'execId': id},
      (event) {
        if (event['kind'] == 'stdout') terminal.write(event['text'] as String);
        if (event['kind'] == 'stderr')
          terminal.writeError(event['text'] as String);
      },
      (_) {},
      startupCancellation: cancellation,
    );
    await connection.ready;
    if (cancellation.cancelled) {
      return execFailure(terminal, flags, 3, 'Interrupted.');
    }
    final work = connection.call('exec.run', {
      'flags': {
        ...flags,
        '--config': config.file.path,
        '--store': endpoint.store,
      },
      'cwd': p.normalize(host.cwd.absolute.path),
      'words': values,
      'images': images,
    });
    removeCancel = cancellation.onCancel(() {
      unawaited(
        connection
            .call('exec.cancel')
            .then<void>((_) {}, onError: (Object _) {}),
      );
    });
    final outcome = await work as Json;
    await connection.through(outcome['cursor'] as int);
    return outcome['code'] as int;
  } catch (error) {
    return execFailure(
      terminal,
      flags,
      cancellation.cancelled ? 3 : 1,
      cancellation.cancelled
          ? 'Interrupted.'
          : error is FormatException
          ? config?.redact(error.message) ?? error.message
          : error is DaemonError
          ? config?.redact(error.message) ?? error.message
          : error is TypeError
          ? 'Invalid configuration field type.'
          : 'Harness daemon exec failed.',
    );
  } finally {
    removeCancel?.call();
    final connection = stream;
    if (connection != null) {
      try {
        if (connection.attached) await connection.call('exec.release');
      } on Exception {
        // The connection was lost or is closing.
      } finally {
        connection.close();
      }
    }
    await signals.cancel();
  }
}

final class _ConnectedFeed implements RemoteSession {
  _ConnectedFeed(
    this._endpoint,
    this._query,
    this._onEvent,
    this._onDisconnect, {
    Cancellation? startupCancellation,
  }) {
    unawaited(_open(startupCancellation));
  }

  final DaemonEndpoint _endpoint;
  final Map<String, String> _query;
  final void Function(Json) _onEvent;
  final void Function(Object) _onDisconnect;
  final _ready = Completer<void>();
  final _waiters = <(int, Completer<void>)>[];
  DaemonConnection? _connection;
  StreamSubscription<Json>? _subscription;
  Object? _failure;
  bool _closed = false;
  int _cursor = 0;
  bool attached = false;

  @override
  Future<void> get ready => _ready.future;

  Future<void> _open(Cancellation? cancellation) async {
    void Function()? removeCancel;
    try {
      final connection = await _endpoint.ensureRunning(
        start: true,
        cancellation: cancellation,
      );
      if (_closed) {
        connection.close();
        return;
      }
      _connection = connection;
      _subscription = connection
          .events(_query)
          .listen(
            (event) {
              if (_closed) return;
              if (event['kind'] == 'ready' && !_ready.isCompleted) {
                attached = true;
                _ready.complete();
              }
              _onEvent(event);
              _cursor = event['cursor'] as int;
              _waiters.removeWhere((waiter) {
                if (waiter.$1 > _cursor) return false;
                waiter.$2.complete();
                return true;
              });
            },
            onError: _disconnect,
            onDone: () =>
                _disconnect(const DaemonError('Harness daemon disconnected.')),
            cancelOnError: true,
          );
      removeCancel = cancellation?.onCancel(() {
        if (!_ready.isCompleted) {
          _disconnect(const DaemonError('Interrupted.'));
        }
      });
      await ready;
    } catch (e) {
      _disconnect(e);
    } finally {
      removeCancel?.call();
    }
  }

  void _disconnect(Object error) {
    if (_closed || _failure != null) return;
    _failure = error;
    if (!_ready.isCompleted) _ready.completeError(error);
    for (final (_, waiter) in _waiters) {
      waiter.completeError(error);
    }
    _waiters.clear();
    _connection?.close();
    _onDisconnect(error);
  }

  @override
  Future<dynamic> call(String method, [Json params = const {}]) async {
    await ready;
    if (_closed || _failure != null) {
      throw const DaemonError('Harness daemon disconnected.');
    }
    return _connection!.call(method, {..._query, ...params});
  }

  @override
  Future<void> through(int cursor) {
    if (_failure case final failure?) return Future.error(failure);
    if (_closed) return Future.error(const DaemonError('Session detached.'));
    if (_cursor >= cursor) return Future.value();
    final waiter = Completer<void>();
    _waiters.add((cursor, waiter));
    return waiter.future;
  }

  @override
  void close() {
    _disconnect(const DaemonError('Session detached.'));
    _closed = true;
    unawaited(_subscription?.cancel());
  }
}
