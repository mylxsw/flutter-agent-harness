import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/engine.dart';
import 'package:flutter_agent_harness/policy.dart' show parsePermissionMode;
import 'package:flutter_agent_harness/durable.dart';
import 'package:flutter_agent_harness/runtime.dart' show ToolFailure, newId;
import 'package:flutter_agent_harness/schedule.dart';
import 'package:flutter_agent_harness/sandbox.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:flutter_agent_harness/transcript.dart';
import 'package:flutter_agent_harness/watcher.dart';
import 'package:path/path.dart' as p;

import '../app/config.dart';
import '../app/controller.dart';
import '../app/exec_command.dart';
import '../app/host.dart';
import '../app/interactions.dart';
import '../app/redaction.dart';
import '../app/workspace_info.dart';
import 'external_agents.dart';
import 'feed.dart';
import 'transport.dart';

Map<String, String> _execFlags(Json rawFlags) {
  const switches = {
    '-p',
    '--plain',
    '--standalone',
    '--local',
    '--color',
    '--no-color',
    '--continue',
    '--json',
    '--sandbox',
    '--no-sandbox',
  };
  const options = {
    '--config',
    '--workspace',
    '--store',
    '--model',
    '--profile',
    '--permission-mode',
    '--schema',
    '--max-turns',
    '--budget-usd',
    '--session',
  };
  final flags = <String, String>{};
  for (final MapEntry(:key, :value) in rawFlags.entries) {
    if (!(switches.contains(key) && value == 'true' ||
        options.contains(key) && value is String)) {
      throw const DaemonError('Invalid exec flags.', -32602);
    }
    flags[key] = value as String;
  }
  if (flags.containsKey('--sandbox') && flags.containsKey('--no-sandbox')) {
    throw const DaemonError('Choose either --sandbox or --no-sandbox.', -32602);
  }
  if (flags['--permission-mode'] case final mode?) parsePermissionMode(mode);
  return flags;
}

Future<void> serveDaemon(String store, HarnessHost host) async {
  final listener = await DaemonListener.bind(store);
  if (listener == null) return;
  _Daemon? daemon;
  final signals = <StreamSubscription<ProcessSignal>>[];
  try {
    final running = daemon = _Daemon(listener, store, host);
    if (!Platform.isWindows) {
      for (final signal in [ProcessSignal.sigterm, ProcessSignal.sigint]) {
        signals.add(signal.watch().listen((_) => running.stop()));
      }
    }
    listener.server.listen((request) => unawaited(running.handle(request)));
    await running.stopped.future;
  } finally {
    try {
      await daemon?.close();
    } finally {
      for (final signal in signals) {
        await signal.cancel();
      }
      await listener.close();
    }
  }
}

final class _Daemon {
  _Daemon(this.listener, this.store, this.host)
    : _idleTimeout = host.environment[detachedDaemonEnvironment] == '1'
          ? _detachedIdleTimeout(host)
          : null {
    final watcher = _watcher;
    if (watcher != null) {
      try {
        engine.orchestrator;
        _externalEvents = watcher.wakeups.listen(
          (_) => _drainExternal(),
          onError: (Object _, StackTrace _) => _externalDiagnostic(),
        );
        watcher.start();
        _drainExternal();
      } catch (_) {
        watcher.close();
        rethrow;
      }
    }
    if (watcher == null &&
        !Platform.isWindows &&
        Directory(p.join(store, 'tasks')).existsSync()) {
      try {
        engine.orchestrator;
      } on SessionBusy {
        // A standalone host already owns the ledger.
      }
    }
    if (!Platform.isWindows && _scheduleDirectory.existsSync()) {
      _restoreSchedules(reportFailure: true);
    }
    // A detached session may become idle when its last background job exits.
    _sessionSweep = Timer.periodic(const Duration(seconds: 1), (_) {
      _trimSessions();
      engine.sweepTasks();
      if (_retryExternal) _drainExternal();
      _stopIfIdle();
    });
  }

  static const _idleSessionLimit = 16;

  static Duration _detachedIdleTimeout(HarnessHost host) {
    final seconds = int.tryParse(
      host.environment['HARNESS_DAEMON_IDLE_SECONDS'] ?? '',
    );
    return Duration(seconds: seconds != null && seconds > 0 ? seconds : 30);
  }

  final DaemonListener listener;
  final String store;
  final HarnessHost host;
  final stopped = Completer<void>();
  final Duration? _idleTimeout;
  final _idleTime = Stopwatch();
  int _activeRequests = 0;
  late final _watcher = daemonExternalWatches(store, host.environment);
  StreamSubscription<TaskWake>? _externalEvents;
  final _resuming = <String, Future<void>>{};
  final _projectedExternalWakes = <String, ({String owner, String task})>{};
  bool _retryExternal = false;
  late final engine = HarnessEngine(
    externalApprovals: true,
    taskDirectory: Platform.isWindows ? null : Directory(store),
    externalWatches: _watcher,
  );
  final sessions = <String, _Session>{};
  final _retiring = <String, Future<void>>{};
  late final Timer _sessionSweep;
  int _sessionCursor = 0;
  final executions = <String, _Execution>{};

  /// No turn or exec is in flight, so replacing this daemon cannot cut work.
  bool get _idle =>
      executions.isEmpty && !sessions.values.any((session) => session.running);
  ScheduleManager? _schedules;
  Timer? _scheduleStartupRetry;
  final _scheduleEngine = HarnessEngine();
  Directory get _scheduleDirectory => Directory(p.join(store, 'schedules'));

  ScheduleManager _scheduleManager() {
    if (Platform.isWindows) {
      throw const DaemonError('Schedules require POSIX.');
    }
    final manager = _schedules ??= ScheduleManager(
      _scheduleDirectory,
      run: _runSchedule,
      recoverSession: _recoverScheduledSession,
      onError: (_, _) => _scheduleDiagnostic(),
    );
    _scheduleStartupRetry?.cancel();
    _scheduleStartupRetry = null;
    return manager;
  }

  void _restoreSchedules({bool reportFailure = false}) {
    if (stopped.isCompleted) return;
    try {
      _scheduleManager();
    } on Object {
      if (reportFailure) _scheduleDiagnostic();
      _scheduleStartupRetry = Timer(
        const Duration(seconds: 1),
        _restoreSchedules,
      );
    }
  }

  String? _recoverScheduledSession(String id, int occurrence) {
    for (final directory in SessionStore(Directory(store)).list()) {
      try {
        final sessionId = p.basename(directory.path);
        if (Session.history(directory).firstOrNull
            case {
              'type': 'sessionCreated',
              'sessionId': final String savedSession,
              'schedule': {
                'id': final String savedId,
                'occurrence': final int savedRun,
              },
            }
            when sessionId == savedSession &&
                id == savedId &&
                occurrence == savedRun) {
          return sessionId;
        }
      } on Object {
        // An unreadable journal cannot identify a scheduled result.
      }
    }
    return null;
  }

  void _scheduleDiagnostic() => host.terminal.writeError(
    'Harness daemon could not reconcile schedules.\n',
  );

  Map<String, String> _scheduleFlags(Json job) => {
    '--store': store,
    '--workspace': job['workspace'] as String,
    '--permission-mode': 'plan',
    if (job['config'] case final String config) '--config': config,
    if (job['model'] case final String model) '--model': model,
    if (job['profile'] case final String profile) '--profile': profile,
  };

  Future<int> _runSchedule(
    Json job,
    void Function(String) sessionStarted,
  ) async {
    final id = newId();
    final execution = _execution(id);
    try {
      final result = await execution.run(
        HarnessHost(
          execution.terminal,
          host.os,
          host.environment,
          Directory(job['workspace'] as String),
          clients: host.clients,
        ),
        _scheduleFlags(job),
        [job['prompt'] as String],
        const [],
        _scheduleEngine,
        schedule: (
          id: job['scheduleId'] as String,
          occurrence: job['occurrence'] as int,
          sessionStarted: sessionStarted,
        ),
      );
      return result['code'] as int;
    } finally {
      _releaseExecution(id);
    }
  }

  void stop() {
    if (!stopped.isCompleted) stopped.complete();
  }

  void _stopIfIdle() {
    final timeout = _idleTimeout;
    if (timeout == null || stopped.isCompleted) return;
    if (_activeRequests != 0 ||
        !_idle ||
        _retiring.isNotEmpty ||
        engine.hasRunningTasks ||
        _retryExternal ||
        _resuming.isNotEmpty ||
        _watcher?.hasPendingWork == true ||
        _scheduleStartupRetry != null ||
        _schedules?.hasPendingWork == true ||
        sessions.values.any(_hasLiveJobs)) {
      _resetIdleTime();
      return;
    }
    _idleTime.start();
    if (_idleTime.elapsed >= timeout && listener.claimIdleShutdown()) stop();
  }

  void _resetIdleTime() => _idleTime
    ..stop()
    ..reset();

  Future<void> close() async {
    _sessionSweep.cancel();
    _scheduleStartupRetry?.cancel();
    await _externalEvents?.cancel();
    final scheduleClose = _schedules?.close();
    final outstanding = executions.values.toList();
    for (final execution in outstanding) {
      execution.terminal.interrupt();
    }
    try {
      await Future.wait([
        ?scheduleClose,
        ..._retiring.values,
        ...sessions.values.map((session) => session.close()),
        ...outstanding.map((execution) => execution.close()),
        ..._resuming.values,
      ]);
    } finally {
      _watcher?.close();
      await Future.wait([engine.close(), _scheduleEngine.close()]);
    }
  }

  void _externalDiagnostic() {
    if (host.environment[detachedDaemonEnvironment] != '1') {
      host.terminal.writeError(
        'Harness daemon could not reconcile external work.\n',
      );
    }
  }

  void _drainExternal() {
    final watcher = _watcher;
    if (stopped.isCompleted || watcher == null) return;
    final tasks = engine.orchestrator!;
    _retryExternal = false;
    // The task ledger must be durable before the parent can resume. A wake
    // left behind by a kill can be projected again using its ledger serial.
    for (final wake in watcher.pendingWakeups) {
      try {
        _projectedExternalWakes.putIfAbsent(
          wake.id,
          () => (owner: tasks.applyExternalWake(wake), task: wake.parent),
        );
      } catch (_) {
        _retryExternal = true;
        _externalDiagnostic();
      }
    }
    for (final owner in tasks.externalOwners) {
      if (sessions[owner]?.running == true || _resuming.containsKey(owner)) {
        _retryExternal = true;
        continue;
      }
      try {
        final journal = Directory(p.join(store, owner));
        if (!journal.existsSync()) {
          _retryExternal = true;
          continue;
        }
        final transcript = Transcript.fold(Session.history(journal));
        // An outside writer may still be flushing a row we just read.
        // Wait for it to release the lock before reconciling the journal.
        if (SessionWriter.active(journal)) {
          _retryExternal = true;
          continue;
        }
        if (transcript.interruptedExternalResume != null &&
            transcript.externalResumeIntervention == null) {
          _resuming[owner] = _recoverExternal(owner, journal);
          continue;
        }
        final pause = transcript.pause;
        final spec = pause?['reason'] == 'awaitingTasks'
            ? pause!['taskWait'] as Json
            : null;
        final context = spec?['hostResume'];
        if (context is Json) {
          if (tasks.readyToResume(owner, spec!)) {
            _resuming[owner] = _resumeExternal(owner, pause!, context);
            continue;
          } else if (!_retiring.containsKey(owner)) {
            _session(owner).prepareExternalSandbox(
              pause!['sequence'] as int,
              context['config'] as String,
              store,
              enabled: context['sandboxEnabled'] as bool? ?? true,
            );
          }
        }
        _acknowledgeProjectedWakes(
          watcher,
          owner,
          transcript,
          waiting: context is Json ? (spec!['taskIds'] as List).toSet() : {},
        );
      } catch (_) {
        _retryExternal = true;
        _externalDiagnostic();
      }
    }
  }

  void _acknowledgeProjectedWakes(
    TaskWatcher watcher,
    String owner,
    Transcript transcript, {
    required Set<Object?> waiting,
  }) {
    final projected = _projectedExternalWakes.entries
        .where((entry) => entry.value.owner == owner)
        .toList();
    if (projected.isEmpty) return;
    final outcomes = transcript.externalWakeOutcomes;
    for (final entry in projected) {
      // Failed attempts leave the checkpoint in place. A later checkpoint
      // may reuse a task, but only the recorded wake IDs are settled there.
      if (outcomes.pending.contains(entry.key) ||
          !outcomes.settled.contains(entry.key) &&
              waiting.contains(entry.value.task)) {
        _retryExternal = true;
        continue;
      }
      try {
        watcher.acknowledge(entry.key);
        _projectedExternalWakes.remove(entry.key);
      } catch (_) {
        _retryExternal = true;
        _externalDiagnostic();
      }
    }
  }

  Json? _interventionNotice(Json? event) => event == null
      ? null
      : {
          'requestId': event['requestId'],
          'runId': event['runId'],
          'reason': event['reason'],
        };

  Future<void> _recoverExternal(String owner, Directory journal) async {
    try {
      final session = DurableSession(
        journal,
        store: SessionStore(Directory(store)),
      );
      try {
        await session.recover(externalResumeOnly: true);
      } finally {
        await session.close();
      }
      final state = Transcript.fold(Session.history(journal));
      final intervention = state.externalResumeIntervention;
      if (intervention != null) {
        final feed = sessions[owner]?.feed;
        if (feed != null) {
          final notice = _interventionNotice(intervention);
          feed.externalIntervention = notice;
          feed.send('externalIntervention', {'value': notice});
        }
      }
    } catch (_) {
      _externalDiagnostic();
    } finally {
      _resuming.remove(owner);
      _retryExternal = true;
    }
  }

  Future<void> _resumeExternal(String owner, Json pause, Json context) async {
    try {
      await _withSession(
        owner,
        (session) => _sessionTurn(session, {
          ...context,
          'requestId': externalResumeRequest(pause),
          'expectedPauseSequence': pause['sequence'],
          'text': '',
          'images': <String>[],
          'resume': true,
        }),
      );
    } catch (_) {
      _externalDiagnostic();
    } finally {
      _resuming.remove(owner);
      _retryExternal = true;
    }
  }

  Future<Json> _sessionTurn(_Session session, Json params) {
    final configPath = File(params['config'] as String);
    final cwd = Directory(params['cwd'] as String);
    final workHost = HarnessHost(
      host.terminal,
      host.os,
      host.environment,
      cwd,
      clients: host.clients,
    );
    final flags = {
      '--store': store,
      '--workspace': session.workspace,
      '--config': configPath.path,
      '--model': params['model'] as String,
      '--permission-mode': parsePermissionMode(
        params['permissionMode'] as String,
      ),
      if (params['sandboxEnabled'] case final bool enabled)
        enabled ? '--sandbox' : '--no-sandbox': 'true',
    };
    final config = Settings(workHost, flags);
    return session.turn(
      config,
      params,
      resumeContext: _watcher == null
          ? null
          : {
              'config': File(p.absolute(cwd.path, configPath.path)).path,
              'cwd': cwd.absolute.path,
              'model': flags['--model'],
              'permissionMode': flags['--permission-mode'],
              'sandboxEnabled': config.sandboxEnabled,
            },
    );
  }

  Future<void> handle(HttpRequest request) async {
    _activeRequests++;
    final response = request.response;
    try {
      final body = <int>[];
      await for (final chunk in request.timeout(const Duration(seconds: 10))) {
        if (body.length + chunk.length > maxRequestBytes) {
          response.statusCode = HttpStatus.requestEntityTooLarge;
          await response.close();
          return;
        }
        body.addAll(chunk);
      }
      if (!listener.authenticate(request, body)) {
        response.statusCode = HttpStatus.unauthorized;
        await response.close();
        return;
      }
      _resetIdleTime();
      if (request.method == 'GET' && request.uri.path == '/events') {
        if (stopped.isCompleted) {
          throw const DaemonError('Harness daemon is stopping.');
        }
        final query = request.uri.queryParameters;
        final after = query['after'] ?? request.headers.value('last-event-id');
        final cursor = int.tryParse(after ?? '');
        switch (query) {
          case {'sessionId': final String id}:
            await _withSession(
              id,
              (session) => session.feed.attach(response, cursor),
            );
          case {'execId': final String id}:
            await _execution(id).feed.attach(response, cursor);
          default:
            throw const DaemonError('Expected a session or exec identifier.');
        }
        return;
      }
      if (request.method != 'POST' || request.uri.path != '/rpc') {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }
      final (reply, stopping) = await _rpc(body);
      if (reply == null) {
        response.statusCode = HttpStatus.noContent;
      } else {
        response.headers.contentType = ContentType.json;
        response.write(jsonEncode(reply));
      }
      await response.close();
      if (stopping) stop();
    } on DaemonError {
      response.statusCode = HttpStatus.badRequest;
      await _closeResponse(response);
    } on Exception {
      await _closeResponse(response);
    } finally {
      _activeRequests--;
    }
  }

  Future<void> _closeResponse(HttpResponse response) async {
    try {
      await response.close();
    } on IOException {
      // A disconnected client does not own the turn.
    }
  }

  Json _rpcError(int code, String message, [Object? id]) => {
    'jsonrpc': '2.0',
    'id': id,
    'error': {'code': code, 'message': message},
  };

  Future<(Object?, bool)> _rpc(List<int> body) async {
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(body));
    } on FormatException {
      return (_rpcError(-32700, 'Parse error'), false);
    }
    if (decoded is List) {
      if (decoded.isEmpty || decoded.length > 64) {
        return (_rpcError(-32600, 'Invalid batch size'), false);
      }
      final replies = await Future.wait(decoded.map(_request));
      final messages = [for (final (reply, _) in replies) ?reply];
      return (
        messages.isEmpty ? null : messages,
        replies.any((entry) => entry.$2),
      );
    }
    return _request(decoded);
  }

  Future<(Json?, bool)> _request(Object? request) async {
    if (request is! Json ||
        request['jsonrpc'] != '2.0' ||
        request['method'] is! String ||
        (request['id'] != null &&
            request['id'] is! String &&
            request['id'] is! num)) {
      return (_rpcError(-32600, 'Invalid request'), false);
    }
    final id = request['id'];
    final notification = !request.containsKey('id');
    (Json?, bool) error(int code, String message) =>
        (notification ? null : _rpcError(code, message, id), false);
    final params = request['params'] ?? <String, dynamic>{};
    if (params is! Json) return error(-32602, 'Expected named params');
    try {
      final result = await _dispatch(request['method'] as String, params);
      final stopping = request['method'] == 'daemon.stop';
      return (
        notification ? null : {'jsonrpc': '2.0', 'id': id, 'result': result},
        stopping,
      );
    } on DaemonError catch (e) {
      return error(e.code, e.message);
    } on ToolFailure catch (failure) {
      return error(-32602, failure.reason);
    } on SessionBusy {
      return error(-32001, 'The task ledger is busy.');
    } on TypeError {
      return error(-32602, 'Invalid params');
    } on FormatException {
      return error(-32602, 'Invalid session or command configuration');
    } catch (_) {
      return error(-32603, 'Harness daemon operation failed');
    }
  }

  _Session _session(String id) {
    // Directory names are generated by SessionStore. Check identity before
    // opening an existing session and never follow a symlink from an RPC ID.
    if (!RegExp(r'^[a-zA-Z0-9_-]{1,100}$').hasMatch(id)) {
      throw const DaemonError('Invalid session ID.', -32602);
    }
    // Touch on attach or turn so the least recently used idle entries go first.
    final existing = sessions.remove(id);
    return sessions[id] = existing ?? _restoreSession(id);
  }

  _Session _restoreSession(String id) {
    final path = p.join(store, id);
    if (FileSystemEntity.typeSync(path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw const DaemonError('Unknown session.', -32602);
    }
    final history = Session.history(Directory(path));
    final workspace = history.firstOrNull?['workspace'];
    if (workspace is! String || history.first['sessionId'] != id) {
      throw const DaemonError('Invalid session.', -32602);
    }
    return _Session(
      id,
      workspace,
      engine,
      EventFeed(nextCursor: () => ++_sessionCursor)
        ..externalIntervention = _interventionNotice(
          Transcript.fold(history).externalResumeIntervention,
        ),
    );
  }

  Future<T> _withSession<T>(
    String id,
    FutureOr<T> Function(_Session) use,
  ) async {
    var closing = _retiring[id];
    while (closing != null) {
      await closing;
      closing = _retiring[id];
    }
    if (stopped.isCompleted) {
      throw const DaemonError('Harness daemon is stopping.');
    }
    final session = _session(id);
    try {
      // The action attaches or marks its turn active before yielding.
      return await use(session);
    } finally {
      _trimSessions();
    }
  }

  void _trimSessions() {
    if (stopped.isCompleted || sessions.length <= _idleSessionLimit) return;
    final idle = <_Session>[];
    for (final session in sessions.values) {
      if (session.feed.attached ||
          session.running ||
          session.feed.prompt != null ||
          engine.hasLiveTasks(session.id))
        continue;
      if (!_hasLiveJobs(session)) idle.add(session);
    }
    final excess = idle.length - _idleSessionLimit;
    if (excess <= 0) return;
    for (final session in idle.take(excess)) {
      sessions.remove(session.id);
      _retiring[session.id] = _closeIdleSession(session);
    }
  }

  bool _hasLiveJobs(_Session session) {
    final durable = session.controller?.session;
    durable?.flushIdleJobEvents();
    return durable?.hasLiveJobs == true;
  }

  Future<void> _closeIdleSession(_Session session) async {
    try {
      await session.close();
    } catch (_) {
      // An idle cleanup failure should not stop other sessions or strand IDs.
      if (host.environment[detachedDaemonEnvironment] != '1') {
        host.terminal.writeError(
          'Harness daemon could not close an idle session.\n',
        );
      }
    } finally {
      _retiring.remove(session.id);
    }
  }

  _Execution _execution(String id) {
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) {
      throw const DaemonError('Invalid exec ID.', -32602);
    }
    return executions.putIfAbsent(id, () {
      final execution = _Execution();
      execution.feed.onEmpty = () => _releaseExecution(id);
      return execution;
    });
  }

  void _releaseExecution(String id) {
    final execution = executions[id];
    if (execution == null || execution.running) return;
    executions.remove(id);
    unawaited(execution.close());
  }

  Future<dynamic> _dispatch(String method, Json params) async {
    if (stopped.isCompleted) {
      throw const DaemonError('Harness daemon is stopping.');
    }
    switch (method) {
      case 'daemon.ping':
        return {
          'version': protocolVersion,
          'pid': pid,
          'build': harnessVersion,
          'idle': _idle,
        };
      case 'daemon.stop':
        return {'stopping': true};
      case 'schedule.list':
        return _scheduleManager().list();
      case 'schedule.add':
        if (params.containsKey('flags')) {
          final rawFlags = params['flags'];
          if (rawFlags is! Json || rawFlags.isNotEmpty) {
            throw const DaemonError(
              'schedule.add requires named options and accepts only an empty flags object.',
              -32602,
            );
          }
        }
        final flags = _scheduleFlags(params);
        final config = Settings(host, flags);
        final validated = validateExecOptions(config);
        return _scheduleManager().add(
          prompt: params['prompt'] as String,
          workspace: validated.workspace.path,
          everySeconds: params['everySeconds'] as int,
          maxRuns: params['maxRuns'] as int,
          config: config.file.path,
          model: params['model'] as String?,
          profile: params['profile'] as String?,
        );
      case 'schedule.pause':
        return _scheduleManager().pause(params['scheduleId'] as String);
      case 'schedule.delete':
        return {
          'deleted': _scheduleManager().delete(params['scheduleId'] as String),
        };
      case 'task.list' ||
          'task.workItems' ||
          'task.team' ||
          'task.status' ||
          'task.message' ||
          'task.cancel' ||
          'task.merge':
        final tasks = engine.orchestrator;
        if (tasks == null)
          throw const DaemonError('Task orchestration is unavailable.');
        final owner = params['sessionId'] as String;
        _session(owner);
        final id = params['taskId'] as String?;
        if (method == 'task.list') return tasks.listSession(owner);
        if (method == 'task.team') return tasks.teamStatus(owner);
        if (method == 'task.workItems') return tasks.workItemsFor(owner);
        if (id == null) throw const DaemonError('Expected task ID.', -32602);
        return switch (method) {
          'task.status' => tasks.statusFor(owner, id),
          'task.message' =>
            await tasks.messageExternal(owner, id, params) ??
                tasks.message(owner, id, params),
          'task.cancel' => await tasks.cancel(owner, id),
          _ => {
            'commit': tasks.merge(owner, id, params['reviewedTree'] as String),
          },
        };

      case 'task.approve':
        final tasks = engine.orchestrator;
        if (tasks == null)
          throw const DaemonError('Task orchestration is unavailable.');
        final owner = params['sessionId'] as String;
        _session(owner);
        await tasks.answerExternalApproval(
          owner,
          params['taskId'] as String,
          params['requestId'] as String,
          params['optionId'] as String?,
        );
        return {'accepted': true};

      case 'session.turn':
        if (params.containsKey('sandboxEnabled') &&
            params['sandboxEnabled'] is! bool) {
          throw const FormatException('sandboxEnabled must be true or false.');
        }
        // The expected pause sequence is internal to the auto-resume path.
        return _withSession(
          params['sessionId'] as String,
          (session) => _sessionTurn(
            session,
            {...params}..remove('expectedPauseSequence'),
          ),
        );
      case 'session.cancel':
        final session = sessions[params['sessionId'] as String];
        final requestId = params['requestId'] as String;
        if (session == null ||
            session.feed.requestId != requestId ||
            session.cancellation == null) {
          return false;
        }
        session.cancellation!.cancel();
        return true;
      case 'session.steer':
        final controller = sessions[params['sessionId'] as String]?.controller;
        if (controller == null) return false;
        await controller.steer(params['text'] as String);
        return true;
      case 'approval.submit':
        final origin = params['origin'] as Json;
        final sessionId = origin['sessionId'] as String;
        if (sessionId != params['sessionId']) {
          throw const DaemonError('Approval session mismatch.', -32602);
        }
        final response = engine.approvals.submit(
          approvalId: params['approvalId'] as String,
          payloadDigest: params['payloadDigest'] as String,
          origin: (
            sessionId: sessionId,
            runId: origin['runId'] as String,
            toolCallId: origin['toolCallId'] as String,
          ),
          response: (
            grant: params['grant'] as String,
            reason: params['reason'] as String?,
          ),
        );
        return {'receipt': response.name};
      case 'question.submit':
        if (params['taskId'] case final String taskId) {
          return engine.orchestrator?.message(
                params['sessionId'] as String,
                taskId,
                params,
              )['accepted'] ??
              false;
        }
        return sessions[params['sessionId'] as String]?.answer(
              params['questionId'] as String,
              params['answer'] as Json,
            ) ??
            false;
      case 'exec.run':
        final id = params['execId'] as String;
        final flags = _execFlags(params['flags'] as Json);
        final cwd = Directory(params['cwd'] as String);
        final words = List<String>.from(params['words']);
        final images = List<String>.from(params['images']);
        final execution = _execution(id);
        try {
          final execHost = HarnessHost(
            execution.terminal,
            host.os,
            host.environment,
            cwd,
            clients: host.clients,
          );
          final config = Settings(execHost, flags);
          if (canonicalStorePath(config.store) != store) {
            throw const DaemonError('Exec store mismatch.', -32602);
          }
          flags['--store'] = store;
          return await execution.run(execHost, flags, words, images, engine);
        } finally {
          if (!execution.feed.attached) _releaseExecution(id);
        }
      case 'exec.cancel':
        executions[params['execId'] as String]?.terminal.interrupt();
        return true;
      case 'exec.release':
        _releaseExecution(params['execId'] as String);
        return true;
      default:
        throw const DaemonError('Method not found', -32601);
    }
  }
}

final class _Session implements AgentView {
  _Session(this.id, this.workspace, this.engine, this.feed);

  final String id, workspace;
  final HarnessEngine engine;
  final EventFeed feed;
  AgentController? controller;
  Cancellation? cancellation;
  Future<Json>? _work;
  bool _closing = false;
  Completer<Json?>? _question;
  String? _questionId;
  StreamRedactor? _deltaRedactor;
  final _taskPrompts = <String, Json>{};
  String? _shownPrompt;

  void _publishPrompt() {
    final prompt = _taskPrompts.values.firstOrNull;
    final value = prompt?['value'] as Json?;
    final id = (value?['approvalId'] ?? value?['questionId']) as String?;
    if (id == _shownPrompt) return;
    if (_shownPrompt != null) feed.send('dismiss');
    _shownPrompt = id;
    feed.prompt = prompt;
    if (prompt != null) feed.send(prompt['kind'] as String, {'value': value});
  }

  ({int sequence, SandboxVerification verification})? _preparedSandbox;

  void prepareExternalSandbox(
    int sequence,
    String configPath,
    String storePath, {
    required bool enabled,
  }) {
    if (_preparedSandbox?.sequence == sequence) return;
    // On restart the old controller is gone. Verify the paused turn's policy
    // while the external task is still pending, before the resume needs it.
    _preparedSandbox = (
      sequence: sequence,
      verification: SandboxVerification.detect(
        controllerSandboxPolicy(
          workspace,
          configPath: configPath,
          storePath: storePath,
          enabled: enabled,
        ),
      ),
    );
  }

  SandboxVerification _verifyExternalSandbox(
    int sequence,
    SandboxPolicy policy,
  ) {
    final prepared = _preparedSandbox;
    _preparedSandbox = null;
    if (prepared != null && prepared.sequence == sequence) {
      final checked = prepared.verification.policy;
      if (checked.workspace == policy.workspace &&
          checked.enabled == policy.enabled &&
          checked.network == policy.network &&
          checked.scratch == policy.scratch &&
          checked.maskedPaths.length == policy.maskedPaths.length &&
          checked.maskedPaths.containsAll(policy.maskedPaths)) {
        return prepared.verification;
      }
    }
    return SandboxVerification.detect(policy);
  }

  bool get running => _work != null;

  String redact(String text) => controller?.redactApprovalValue(text) ?? text;

  void _startTurn(String requestId, Cancellation token) {
    cancellation = token;
    if (_closing) token.cancel();
    // The controller can start a queued turn inside the original RPC.
    if (feed.requestId != requestId) {
      feed.requestId = requestId;
      feed.send('started', {'requestId': requestId});
    }
  }

  Future<Json> turn(Settings config, Json params, {Json? resumeContext}) {
    if (_work != null)
      throw const DaemonError(
        'A turn is already running in this session.',
        -32001,
      );
    final text = params['text'] as String;
    final requestId = params['requestId'] as String;
    final images = List<String>.from(params['images']);
    final resume = params['resume'] as bool;
    final expectedPauseSequence = params['expectedPauseSequence'] as int?;
    final addTokens = params['addTokens'] as int?;
    final addCost = params['addCost'] as int?;
    final old = controller;
    final token = Cancellation();
    return _work = Future.microtask(() async {
      AgentController? agent;
      Json? result;
      _startTurn(requestId, token);
      try {
        // Keep the session object across turns so background jobs survive.
        // Reload caller settings and capabilities for each new turn.
        agent = AgentController(
          config,
          Directory(workspace),
          engine: engine,
          sandboxVerifier: expectedPauseSequence == null
              ? null
              : (policy) =>
                    _verifyExternalSandbox(expectedPauseSequence, policy),
        )..view = this;
        agent.initialize(banner: false, sessionNotices: false);
        if (old != null) {
          agent.session = old.session;
        } else {
          agent.bind(
            Directory(p.join(config.store.path, id)),
            // The durable session survives controller and credential reloads.
            journalRedactor: (text) => controller!.config.redact(text),
            readOfflineInputPolicy: () => controller!.offlineInputPolicy(),
          );
        }
        controller = agent;
        if (old != null) await old.capabilities.close();
        feed.sandbox = agent.sandbox.toJson();
        feed.send('sandbox', {'sandbox': feed.sandbox});
        agent.pendingImagePaths = images;
        _deltaRedactor = StreamRedactor(config.secrets);
        final outcome = await agent.turn(
          text,
          requestId: requestId,
          resume: resume,
          taskResumeContext: resumeContext,
          detaching: () => _closing,
          expectedPauseSequence: expectedPauseSequence,
          addTokens: addTokens,
          addCost: addCost,
          cancellation: token,
          onTurnStarted: _startTurn,
        );
        result = {
          'turnId': outcome.turnId,
          'status': outcome.status,
          'code': outcome.code,
          'answer': outcome.answer == null ? null : redact(outcome.answer!),
          'duplicate': outcome.duplicate,
        };
      } catch (error) {
        if (!identical(controller, agent)) await agent?.capabilities.close();
        final message = error is FormatException
            ? config.redact(error.message)
            : 'Harness could not run the session turn.';
        throw DaemonError(message);
      } finally {
        _question = null;
        _questionId = null;
        _deltaRedactor = null;
        cancellation = null;
        feed.send('ended', {'requestId': feed.requestId});
        feed.requestId = null;
        feed.clearHistory();
        _taskPrompts.removeWhere(
          (_, prompt) => prompt['value']['taskId'] == null,
        );
        _shownPrompt = null;
        _publishPrompt();
        _work = null;
      }
      return {...result, 'cursor': feed.cursor};
    });
  }

  bool answer(String questionId, Json answer) {
    final question = _question;
    if (_questionId != questionId ||
        question == null ||
        question.isCompleted ||
        cancellation?.cancelled != false) {
      return false;
    }
    final proposal = feed.prompt?['value'] as Json?;
    final options = proposal?['options'] as List? ?? const [];
    final valid = switch (answer) {
      {'decline': true} => answer.length == 1,
      {'choice': final String choice} =>
        answer.length == 1 && options.any((option) => option['id'] == choice),
      {'text': final String text} =>
        answer.length == 1 && options.isEmpty && text.trim().isNotEmpty,
      _ => false,
    };
    if (!valid) return false;
    question.complete(answer);
    return true;
  }

  Future<void> close() async {
    _closing = true;
    cancellation?.cancel();
    try {
      try {
        await _work;
      } on Exception {
        // Turn failure already reached its caller.
      }
      await controller?.close();
    } finally {
      await feed.close();
    }
  }

  @override
  void info(String title, Json fields) =>
      feed.send('info', {'title': title, 'value': _safe(fields)});
  @override
  void notice(String message) => feed.send('notice', {'text': redact(message)});
  @override
  void usageFooter(String message) =>
      feed.send('usageFooter', {'text': redact(message)});
  @override
  void usageReport(String message) =>
      feed.send('usageReport', {'text': redact(message)});
  @override
  void delta(String text) {
    final safe = _deltaRedactor?.add(text) ?? redact(text);
    if (safe.isNotEmpty) feed.send('delta', {'text': safe});
  }

  @override
  void finishStream() {
    _flushDelta();
    feed.send('finishStream');
  }

  void _flushDelta() {
    final tail = _deltaRedactor?.flush() ?? '';
    if (tail.isNotEmpty) feed.send('delta', {'text': tail});
  }

  @override
  void turnEnded() {}
  @override
  void cancelled(int completedSteps) =>
      feed.send('cancelled', {'steps': completedSteps});
  @override
  void nonStreamedAnswer(String text) =>
      feed.send('answer', {'text': redact(text)});

  Object? _safe(Object? value) => switch (value) {
    String text => redact(text),
    List values => values.map(_safe).toList(),
    Map<String, dynamic> fields => fields.map(
      (key, value) => MapEntry(key, _safe(value)),
    ),
    _ => value,
  };

  @override
  void event(Json event) {
    if (event['type'] == 'runStarted' || event['type'] == 'runResumed') {
      feed.externalIntervention = null;
    }
    if (const {
      'modelResponded',
      'modelAttemptFailed',
      'modelAttemptAborted',
      'toolProposed',
    }.contains(event['type']))
      _flushDelta();
    final safe = _safe({...event}..remove('images')) as Json;
    for (final key in [
      'type',
      'runId',
      'sessionId',
      'toolCallId',
      'questionId',
    ]) {
      if (event.containsKey(key)) safe[key] = event[key];
    }
    if (event['approvalId'] is String) {
      for (final key in [
        'approvalId',
        'payloadDigest',
        'expiresAt',
        'origin',
      ]) {
        safe[key] = event[key];
      }
      if (event.containsKey('offers')) safe['offers'] = event['offers'];
    }
    feed.send('event', {'value': safe});
    if (event['type'] == 'approvalRequested' && event['approvalId'] is String) {
      _taskPrompts[event['approvalId'] as String] = {
        'kind': 'approval',
        'value': safe,
      };
    } else if (event['type'] == 'questionAsked' && event['taskId'] != null) {
      _taskPrompts[event['questionId'] as String] = {
        'kind': 'question',
        'value': safe,
      };
    } else if (event['type'] == 'approvalDecided' &&
        event['approvalId'] is String) {
      _taskPrompts.remove(event['approvalId'] as String);
    } else if (event['type'] == 'questionClosed' &&
        event['questionId'] is String) {
      _taskPrompts.remove(event['questionId'] as String);
      if (event['questionId'] == _questionId &&
          _question?.isCompleted == false) {
        _question!.complete(null);
      }
    }
    _publishPrompt();
  }

  @override
  Future<ApprovalDecision> approve(Json event) =>
      throw StateError('The engine owns daemon approvals.');

  @override
  Future<Json?> ask(Json question) async {
    _questionId = question['questionId'] as String;
    final pending = _question = Completer<Json?>();
    final safe = _safe(question) as Json;
    safe['questionId'] = _questionId;
    if (question['options'] case final List options) {
      safe['options'] = [
        for (final option in options)
          {'id': option['id'], 'label': redact(option['label'] as String)},
      ];
    }
    _taskPrompts[_questionId!] = {'kind': 'question', 'value': safe};
    _publishPrompt();
    try {
      return await Future.any([
        pending.future,
        cancellation!.signal.then((_) => null),
      ]);
    } finally {
      _taskPrompts.remove(_questionId);
      _publishPrompt();
    }
  }
}

final class _Execution {
  final feed = EventFeed();
  late final terminal = _ExecTerminal(feed);
  Future<Json>? work;
  bool running = false;
  Future<void>? _closing;

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    try {
      await work;
      await terminal.close();
    } finally {
      await feed.close();
    }
  }

  Future<Json> run(
    HarnessHost host,
    Map<String, String> flags,
    List<String> words,
    List<String> images,
    HarnessEngine engine, {
    ScheduledExecution? schedule,
  }) {
    if (work != null)
      throw const DaemonError('Exec request already submitted.', -32001);
    running = true;
    return work = Future.sync(() async {
      try {
        final code = await runExec(
          host,
          flags,
          words,
          images,
          engine: engine,
          schedule: schedule,
        );
        return {'code': code, 'cursor': feed.cursor};
      } finally {
        running = false;
      }
    });
  }
}

final class _ExecTerminal implements Terminal {
  _ExecTerminal(this.feed);
  final EventFeed feed;
  bool _interrupted = false;
  late final StreamController<void> _interrupts =
      StreamController<void>.broadcast(
        onListen: () {
          if (_interrupted) scheduleMicrotask(() => _interrupts.add(null));
        },
      );
  @override
  bool get inputIsTerminal => false;
  @override
  bool get outputIsTerminal => false;
  @override
  bool get supportsAnsi => false;
  @override
  Stream<String> get lines => const Stream.empty();
  @override
  Stream<void> get interrupts => _interrupts.stream;
  @override
  void write(String text) => feed.send('stdout', {'text': text});
  @override
  void writeError(String text) => feed.send('stderr', {'text': text});
  void interrupt() {
    _interrupted = true;
    if (_interrupts.hasListener) _interrupts.add(null);
  }

  Future<void> close() => _interrupts.close();
}
