import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:path/path.dart' as p;

import 'storage.dart';

import 'adapters/storage.dart';
import 'external_agent.dart';
import 'policy_host.dart' show digest;
import 'runtime.dart' show Json, HostFailure;
import 'src/graph_files.dart';
import 'tasks.dart' show redactTaskData;

enum TaskWakeReason { terminal, intervention, stall, milestone }

typedef TaskWake = ({
  String id,
  String taskId,
  String parent,
  TaskWakeReason reason,
  ExternalObservation observation,
});

final class WatchOptions {
  WatchOptions({
    this.interval = const Duration(seconds: 2),
    this.maxInterval = const Duration(seconds: 30),
    this.stallAfter,
    this.deadline,
  }) {
    if (interval <= Duration.zero ||
        maxInterval < interval ||
        (stallAfter != null && stallAfter! <= Duration.zero)) {
      throw ArgumentError('Invalid watch intervals');
    }
  }

  final Duration interval, maxInterval;
  final Duration? stallAfter;
  final DateTime? deadline;

  Json toJson() => {
    'intervalUs': interval.inMicroseconds,
    'maxIntervalUs': maxInterval.inMicroseconds,
    if (stallAfter case final value?) 'stallUs': value.inMicroseconds,
    if (deadline case final value?)
      'deadlineAt': value.toUtc().toIso8601String(),
  };

  factory WatchOptions._read(Json row) => WatchOptions(
    interval: Duration(microseconds: row['intervalUs'] as int),
    maxInterval: Duration(microseconds: row['maxIntervalUs'] as int),
    stallAfter: row['stallUs'] == null
        ? null
        : Duration(microseconds: row['stallUs'] as int),
    deadline: DateTime.tryParse(row['deadlineAt'] as String? ?? ''),
  );
}

final class _Watch {
  _Watch(this.id, this.row)
    : options = WatchOptions._read(row['watch'] as Json);

  final String id;
  final WatchOptions options;
  Json row;
  Timer? timer;
  StreamSubscription<void>? subscription;
  bool busy = false, dirty = false, retry = false;
  DateTime? nextPoll, readAfter;
  Future<void>? cancelling;
  Timer? cancelRetry;
  Duration cancelDelay = const Duration(milliseconds: 200);
  ExternalDispatch? get retryDispatch {
    final staged = row['retryDispatch'] as Json?;
    return staged == null
        ? null
        : ExternalDispatch(
            key: id,
            prompt: staged['prompt'] as String,
            workspace: staged['workspace'] as String,
          );
  }

  String get target => row['target'] as String;
  ExternalReceipt? get receipt =>
      row['receipt'] == null ? null : ExternalReceipt(row['receipt'] as String);
  ExternalObservation get observation =>
      ExternalObservation.fromJson(row['observation'] as Json);
  DateTime get lastProgress => DateTime.parse(row['lastProgress'] as String);
  Duration get delay => Duration(microseconds: row['delayUs'] as int);
}

/// A host owns one watcher store and acknowledges wakeups after resuming the
/// parent. An unacknowledged wake survives restart and may be delivered again.
final class TaskWatcher {
  TaskWatcher(
    Directory directory,
    Map<String, ExternalAgentAdapter> adapters, {
    String Function(String)? redact,
    Map<String, String> workspaces = const {},
  }) : _files = privateDirectory(directory),
       _journal = null,
       _adapters = Map.unmodifiable(adapters),
       _workspaces = Map.unmodifiable(workspaces),
       _redact = redact {
    _lock = lockGraphDirectory(_directory.path);
    if (_lock == null) throw UnsupportedError('Watch store requires POSIX');
    try {
      for (final file
          in _directory.listSync(followLinks: false).whereType<File>()) {
        final id = p.basenameWithoutExtension(file.path);
        if (p.extension(file.path) != '.json' ||
            !RegExp(r'^[0-9a-f]{64}$').hasMatch(id)) {
          continue;
        }
        _restore(id, readExternalJson(file)!);
      }
    } catch (_) {
      closeGraphLock(_lock!);
      rethrow;
    }
  }

  TaskWatcher._stored(
    this._journal,
    this._adapters,
    this._workspaces,
    this._redact,
  ) : _files = null;

  /// Restore all watch states and unacknowledged wakes in one snapshot.
  /// Subscribe before start(). Close the watcher after its orchestrator.
  static Future<TaskWatcher> open(
    JournalStore store, {
    required String namespace,
    required Map<String, ExternalAgentAdapter> adapters,
    String Function(String)? redact,
    Map<String, String> workspaces = const {},
  }) async {
    final journal = await JournalBuffer.acquire(store, (
      collection: 'watches',
      id: namespace,
    ));
    try {
      final watcher = TaskWatcher._stored(
        journal,
        Map.unmodifiable(adapters),
        Map.unmodifiable(workspaces),
        redact,
      );
      for (final entry in journal.rows) {
        watcher._restore(entry['watchId'], entry['record']);
      }
      return watcher;
    } catch (_) {
      await journal.close();
      rethrow;
    }
  }

  void _restore(String id, Json row) {
    final watch = _Watch(id, row);
    final previous = _published[id];
    if (row['schemaVersion'] != 1 ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(id) ||
        previous != null &&
            (previous['parent'] != row['parent'] ||
                previous['target'] != row['target'] ||
                previous['fingerprint'] != row['fingerprint'] ||
                previous['receipt'] != null &&
                    previous['receipt'] != row['receipt'] ||
                previous['watch']['active'] == false &&
                    row['watch']['active'] == true)) {
      throw const FormatException('Invalid watch history');
    }
    _published[id] = row;
    _records[id] = watch;
    _active.remove(id);
    if (row['watch']['active'] == true) _active[id] = watch;
  }

  final Directory? _files;
  Directory get _directory => _files!;
  final JournalBuffer? _journal;
  final _published = <String, Json>{};
  bool get stored => _journal != null;
  bool _closed = false;
  HostFailure? _failure;

  /// A failed writer cannot observe further progress until reopened.
  HostFailure? get failure => _failure;
  bool get _open => !_closed && _failure == null;
  Future<void>? _closing;

  Future<void> flush() async {
    try {
      await _journal?.flush();
    } catch (error, stack) {
      final first = _failure == null;
      final failure = _failure ??= HostFailure('watches', error);
      if (first && !_closed) _wakes.addError(failure, stack);
      Error.throwWithStackTrace(failure, stack);
    }
  }

  final Map<String, ExternalAgentAdapter> _adapters;
  final Map<String, String> _workspaces;
  final String Function(String)? _redact;
  final _records = <String, _Watch>{};
  final _active = <String, _Watch>{};
  final _clears = StreamController<String>.broadcast();

  /// Parent IDs whose committed intervention cleared without a new wake.
  Stream<String> get interventionCleared => _clears.stream;
  final _wakes = StreamController<TaskWake>.broadcast();
  int? _lock;
  bool _started = false;

  Stream<TaskWake> get wakeups => _wakes.stream;
  bool supports(String target) => _adapters.containsKey(target);

  static String taskId(String parent, String idempotencyKey) =>
      externalKey(parent, idempotencyKey);
  Set<String> get activeTaskIds => Set.unmodifiable(
    _published.keys.where((id) => _published[id]!['watch']['active'] == true),
  );
  bool get hasPendingWork =>
      _active.isNotEmpty ||
      _published.values.any(
        (row) =>
            row['watch']['active'] == true ||
            row['cancelPending'] == true ||
            (row['wakes'] as List).isNotEmpty,
      );
  int? pollCount(String id) => _published[id]?['pollCount'] as int?;
  Json? status(String id) {
    final watch = _records[id];
    // The private retry intent may contain the original prompt.
    if (watch == null) return null;
    final row = jsonDecode(jsonEncode(_published[id])) as Json?;
    if (row == null) return null;
    row.remove('retryDispatch');
    if (_isActive(watch) && !watch.busy && watch.nextPoll != null) {
      row['nextPollAt'] = watch.nextPoll!.toUtc().toIso8601String();
    }
    return row;
  }

  Iterable<TaskWake> get pendingWakeups => [
    for (final watch in _records.values)
      for (final row in _published[watch.id]?['wakes'] as List? ?? const [])
        _wake(watch, row as Json),
  ];

  Future<void> acknowledgeAsync(String id) async {
    _acknowledge(id);
    await flush();
  }

  void acknowledge(String id) {
    if (stored) throw StateError('Use acknowledgeAsync for stored watches');
    _acknowledge(id);
  }

  void _acknowledge(String id) {
    _requireStarted();
    final task = _records[id.split('/').first];
    if (task == null || !(task.row['wakes'] as List).any((w) => w['id'] == id))
      return;
    _commit(task, {
      ...task.row,
      'wakes': [
        for (final row in task.row['wakes'] as List)
          if (row['id'] != id) row,
      ],
    });
  }

  /// Subscribe before calling start, or enumerate pendingWakeups afterward.
  void start() {
    if (!_open) throw StateError('Watcher closed');
    if (_started) return;
    _started = true;
    for (final wake in pendingWakeups) {
      _wakes.add(wake);
    }
    for (final watch in _records.values) {
      if (_isActive(watch)) {
        final now = DateTime.now();
        if (_expired(watch, now)) {
          _background(_stop(watch, TaskState.timedOut));
          continue;
        }
        _subscribe(watch);
        watch.nextPoll = now;
        _arm(watch);
      } else if (watch.row['cancelPending'] == true) {
        _background(_cancelAdapter(watch));
      }
    }
  }

  Future<String> dispatchAsync({
    required String target,
    required String parent,
    required String idempotencyKey,
    required String prompt,
    required String workspace,
    WatchOptions? options,
  }) async {
    final id = _admit(
      target: target,
      parent: parent,
      idempotencyKey: idempotencyKey,
      prompt: prompt,
      workspace: workspace,
      options: options,
    );
    await flush();
    return id;
  }

  String dispatch({
    required String target,
    required String parent,
    required String idempotencyKey,
    required String prompt,
    required String workspace,
    WatchOptions? options,
  }) {
    if (stored) throw StateError('Use dispatchAsync for stored watches');
    return _admit(
      target: target,
      parent: parent,
      idempotencyKey: idempotencyKey,
      prompt: prompt,
      workspace: workspace,
      options: options,
    );
  }

  String _admit({
    required String target,
    required String parent,
    required String idempotencyKey,
    required String prompt,
    required String workspace,
    WatchOptions? options,
  }) {
    _requireStarted();
    if (!_adapters.containsKey(target)) throw ArgumentError('Unknown agent');
    if ([
      parent,
      idempotencyKey,
      prompt,
      workspace,
    ].any((s) => s.trim().isEmpty)) {
      throw ArgumentError('External task fields must be nonempty');
    }
    final id = taskId(parent, idempotencyKey);
    final settings = options ?? WatchOptions();
    workspace = _workspaces[target] ?? workspace;
    final fingerprint = digest({
      'target': target,
      'prompt': prompt,
      'workspace': workspace,
      'watch': settings.toJson(),
    });
    if (_records[id] case final existing?) {
      if (existing.row['fingerprint'] != fingerprint) {
        throw StateError('External task idempotency conflict');
      }
      return id;
    }
    final now = DateTime.now();
    final row = <String, dynamic>{
      'schemaVersion': 1,
      'parent': parent,
      'target': target,
      'fingerprint': fingerprint,
      'watch': {...settings.toJson(), 'active': true},
      'observation': const ExternalObservation(TaskState.dispatching).toJson(),
      'lastProgress': now.toUtc().toIso8601String(),
      'delayUs': settings.interval.inMicroseconds,
      'pollCount': 0,
      'wakes': <Json>[],
      'wakeSequence': 0,
    };
    final watch = _Watch(id, row);
    _commit(watch, row);
    _records[id] = _active[id] = watch;
    if (_expired(watch, now)) {
      _background(_stop(watch, TaskState.timedOut));
    } else {
      _background(
        _dispatch(
          watch,
          ExternalDispatch(key: id, prompt: prompt, workspace: workspace),
        ),
      );
    }
    return id;
  }

  Future<void> sendMessage(String id, String message) {
    final (agent, receipt) = _session(id);
    return agent.sendMessage(receipt, message);
  }

  Future<void> answerApproval(String id, String requestId, String? optionId) {
    final (agent, receipt) = _session(id);
    return agent.answerApproval(receipt, requestId, optionId);
  }

  (ExternalAgentAdapter, ExternalReceipt) _session(String id) {
    _requireStarted();
    final watch = _active[id];
    final receipt = _published[id]?['receipt'] == null ? null : watch?.receipt;
    if (watch == null || receipt == null) throw StateError('No active session');
    final agent = _adapters[watch.target];
    if (agent == null) throw StateError('External agent unavailable');
    return (agent, receipt);
  }

  Future<void> cancel(String id) {
    _requireStarted();
    if (_active[id] case final watch?) {
      return _stop(watch, TaskState.cancelled);
    }
    final watch = _records[id];
    return watch?.row['cancelPending'] == true
        ? _cancelAdapter(watch!)
        : flush();
  }

  Future<void> _stop(_Watch watch, TaskState state) {
    _observe(watch, ExternalObservation(state), cancelPending: true);
    return _cancelAdapter(watch);
  }

  Future<void> _cancelAdapter(_Watch watch) {
    watch.cancelRetry?.cancel();
    watch.cancelRetry = null;
    return watch.cancelling ??= _requestCancel(
      watch,
    ).whenComplete(() => watch.cancelling = null);
  }

  Future<void> _requestCancel(_Watch watch) async {
    if (stored) await flush();
    final agent = _adapters[watch.target];
    if (agent == null || !_open) return;
    try {
      await agent.cancel(watch.id, watch.receipt);
      if (_open) _commit(watch, {...watch.row, 'cancelPending': false});
    } on Exception {
      if (!_open) return;
      // Cleanup has its own backoff and never reactivates status observation.
      watch.cancelRetry = Timer(watch.cancelDelay, () {
        _background(_cancelAdapter(watch));
      });
      watch.cancelDelay = Duration(
        milliseconds: (watch.cancelDelay.inMilliseconds * 2).clamp(200, 30000),
      );
    }
    if (stored) await flush();
  }

  Future<void> _dispatch(_Watch watch, ExternalDispatch request) async {
    watch.busy = true;
    _arm(watch);
    try {
      // Consume the proof before invoking the adapter. A crash after this
      // write leaves an ambiguous admission, so recovery only queries receipts.
      if (watch.retryDispatch != null) {
        _commit(watch, {...watch.row}..remove('retryDispatch'));
      }
      if (stored) await flush();
      if (!_isActive(watch) || _expired(watch, DateTime.now())) return;
      ExternalReceipt? receipt;
      try {
        receipt = await _adapters[watch.target]!.dispatch(request);
      } on ExternalDispatchContended {
        if (_isActive(watch)) {
          _commit(watch, {
            ...watch.row,
            'retryDispatch': {
              'prompt': request.prompt,
              'workspace': request.workspace,
            },
          });
          watch.nextPoll = DateTime.now().add(watch.options.interval);
        }
        return;
      } on Exception {
        // The request may have reached the agent. Reconcile by key.
      }
      if (!_isActive(watch)) return;
      if (receipt != null) _attach(watch, receipt);
      watch.nextPoll = DateTime.now();
    } finally {
      watch.busy = false;
      _arm(watch);
    }
  }

  void _attach(_Watch watch, ExternalReceipt receipt) {
    _commit(watch, {...watch.row, 'receipt': receipt.id});
    _afterCommit(() {
      if (_isActive(watch)) _subscribe(watch);
    });
  }

  void _subscribe(_Watch watch) {
    final receipt = watch.receipt;
    final agent = _adapters[watch.target];
    if (receipt == null ||
        agent == null ||
        agent.capabilities.mode == ExternalAgentMode.poll) {
      return;
    }
    watch.subscription = agent
        .changes(receipt)
        ?.listen(
          (_) {
            watch.dirty = true;
            watch.nextPoll = _expedite(watch);
            _arm(watch);
          },
          onError: (Object _, StackTrace _) => _fallback(watch),
          onDone: () => _fallback(watch),
        );
    if (watch.subscription == null) _fallback(watch);
  }

  DateTime _expedite(_Watch watch) {
    final now = DateTime.now();
    final minimum = watch.readAfter;
    return minimum != null && minimum.isAfter(now) ? minimum : now;
  }

  void _fallback(_Watch watch) {
    watch.retry = true;
    watch.nextPoll = _expedite(watch);
    _arm(watch);
  }

  bool _isActive(_Watch watch) => _open && _active[watch.id] == watch;

  DateTime? _stallAt(_Watch watch) {
    final duration = watch.options.stallAfter;
    return duration != null && watch.row['stalled'] != true
        ? watch.lastProgress.add(duration)
        : null;
  }

  bool _expired(_Watch watch, DateTime now) =>
      watch.options.deadline?.isAfter(now) == false;

  void _arm(_Watch watch) {
    watch.timer?.cancel();
    watch.timer = null;
    if (!_isActive(watch)) return;
    final dates = [
      watch.options.deadline,
      _stallAt(watch),
      if (!watch.busy) watch.nextPoll,
    ].whereType<DateTime>().toList()..sort();
    if (dates.isEmpty) return;
    watch.timer = Timer(dates.first.difference(DateTime.now()), () {
      watch.timer = null;
      _background(_tick(watch));
    });
  }

  Future<void> _tick(_Watch watch) async {
    if (!_isActive(watch)) return;
    final now = DateTime.now();
    if (_expired(watch, now)) {
      _background(_stop(watch, TaskState.timedOut));
      return;
    }
    if (_stallAt(watch)?.isAfter(now) == false) {
      _observe(watch, watch.observation, stall: true);
    }
    if (watch.busy || watch.nextPoll?.isAfter(now) != false) {
      _arm(watch);
      return;
    }
    if (watch.retryDispatch case final request?
        when _adapters.containsKey(watch.target)) {
      watch.nextPoll = null;
      await _dispatch(watch, request);
      return;
    }
    // Claim the task before any await. Changes during a read are coalesced.
    watch.busy = true;
    watch.dirty = false;
    watch.nextPoll = null;
    _arm(watch);
    final agent = _adapters[watch.target];
    final count = watch.row['pollCount'] as int;
    var polled = false, retry = false;
    try {
      ExternalObservation observation;
      try {
        var receipt = watch.receipt;
        if (receipt == null && agent != null) {
          receipt = await agent.recover(watch.id);
          if (!_isActive(watch)) return;
          if (receipt != null) _attach(watch, receipt);
        }
        if (agent == null || receipt == null) {
          retry = true;
          observation = ExternalObservation(
            TaskState.waitingInput,
            data: {
              'reason': agent == null ? 'adapterUnavailable' : 'receiptUnknown',
            },
          );
        } else {
          if (stored) await flush();
          if (!_isActive(watch) || _expired(watch, DateTime.now())) return;
          polled = true;
          observation = await agent.poll(receipt);
        }
      } on Exception {
        // Keep the last status on read failures; deadlines and stall still run.
        observation = watch.observation;
        retry = true;
      }
      if (!_isActive(watch)) return;
      final observedAt = DateTime.now();
      if (_expired(watch, observedAt)) {
        _background(_stop(watch, TaskState.timedOut));
        return;
      }
      _observe(watch, observation, pollCount: count + (polled ? 1 : 0));
      if (!_isActive(watch)) return;
      // The next poll is due relative to the observation, so persisting this
      // result does not add disk time to every polling interval.
      watch.readAfter = observedAt.add(watch.options.interval);
      if (watch.dirty) {
        watch.nextPoll = watch.readAfter;
      } else if (retry ||
          watch.retry ||
          agent?.capabilities.mode != ExternalAgentMode.push) {
        watch.nextPoll = observedAt.add(watch.delay);
      }
    } finally {
      watch.busy = false;
      _arm(watch);
    }
  }

  void _observe(
    _Watch watch,
    ExternalObservation observation, {
    int? pollCount,
    bool stall = false,
    bool cancelPending = false,
  }) {
    final previous = watch.observation;
    final intervention =
        observation.state.intervention &&
        (previous.state != observation.state ||
            previous.intervention != observation.intervention);
    final milestone = observation.milestone;
    final seen = (watch.row['milestones'] as List?) ?? const [];
    final newMilestone = milestone != null && !seen.contains(milestone);
    final changed =
        previous.state != observation.state ||
        previous.progress != observation.progress ||
        intervention ||
        newMilestone;
    final reasons = [
      if (observation.state.terminal)
        TaskWakeReason.terminal
      else ...[
        if (stall) TaskWakeReason.stall,
        if (intervention) TaskWakeReason.intervention,
        if (newMilestone) TaskWakeReason.milestone,
      ],
    ];
    final delay = changed
        ? watch.options.interval
        : Duration(
            microseconds: (2 * watch.delay.inMicroseconds).clamp(
              1,
              watch.options.maxInterval.inMicroseconds,
            ),
          );
    var sequence = watch.row['wakeSequence'] as int;
    // Detach mutable adapter data before either the durable or live path
    // captures it. Later adapter mutations must not change a wake.
    final safe =
        jsonDecode(
              jsonEncode(
                _redact == null
                    ? observation.toJson()
                    : {
                        ...observation.toJson(),
                        'data': redactTaskData(observation.data, _redact),
                      },
              ),
            )
            as Json;
    final wakes = [
      for (final reason in reasons)
        {
          'id': '${watch.id}/${++sequence}',
          'reason': reason.name,
          'observation': safe,
        },
    ];
    final row = <String, dynamic>{
      ...watch.row,
      'watch': {
        ...watch.options.toJson(),
        'active': !observation.state.terminal,
      },
      'observation': safe,
      if (pollCount != null) 'pollCount': pollCount,
      if (changed) 'lastProgress': DateTime.now().toUtc().toIso8601String(),
      'delayUs': delay.inMicroseconds,
      'stalled': stall || !changed && watch.row['stalled'] == true,
      'wakeSequence': sequence,
      if (newMilestone) 'milestones': [...seen, milestone],
      if (wakes.isNotEmpty) 'wakes': [...watch.row['wakes'] as List, ...wakes],
      if (cancelPending) 'cancelPending': true,
    };
    if (observation.state.terminal) row.remove('retryDispatch');
    _commit(watch, row);
    if (observation.state.terminal) _unregister(watch);
    if (previous.state.intervention &&
        !observation.state.intervention &&
        !observation.state.terminal) {
      _afterCommit(() {
        if (_open) _clears.add(row['parent'] as String);
      });
    }
    if (wakes.isNotEmpty)
      _afterCommit(() {
        if (!_open) return;
        for (final wake in wakes) _wakes.add(_wake(watch, wake));
      });
  }

  TaskWake _wake(_Watch watch, Json wake) => (
    id: wake['id'] as String,
    taskId: watch.id,
    parent: watch.row['parent'] as String,
    reason: TaskWakeReason.values.byName(wake['reason'] as String),
    observation: ExternalObservation.fromJson(
      jsonDecode(jsonEncode(wake['observation'])) as Json,
    ),
  );

  void _unregister(_Watch watch) {
    _active.remove(watch.id);
    watch.timer?.cancel();
    watch.timer = null;
    if (watch.subscription case final subscription?) {
      watch.subscription = null;
      _background(subscription.cancel());
    }
  }

  File _file(String id) => File(p.join(_directory.path, '$id.json'));

  void _afterCommit(void Function() notify) {
    if (_journal == null) {
      notify();
    } else {
      _journal.afterCommit(notify);
    }
  }

  void _commit(_Watch watch, Json row) {
    if (_journal == null) {
      writeExternalJson(_file(watch.id), row);
    } else {
      _journal.add({'watchId': watch.id, 'record': row});
    }
    watch.row = row;
    final snapshot = _journal?.rows.last['record'] as Json? ?? row;
    _afterCommit(() => _published[watch.id] = snapshot);
    if (stored) _background(flush());
  }

  void _requireStarted() {
    if (_failure case final failure?) throw failure;
    if (!_open || !_started) throw StateError('Watcher is not running');
  }

  void _background(Future<void> operation) {
    unawaited(
      operation.catchError((Object error, StackTrace stack) {
        if (_open) _wakes.addError(error, stack);
      }),
    );
  }

  /// Stops local observation. Active records remain eligible for recovery.
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    final lock = _lock;
    for (final watch in _active.values.toList()) {
      _unregister(watch);
    }
    for (final watch in _records.values) {
      watch.cancelRetry?.cancel();
    }
    _lock = null;
    if (lock != null) closeGraphLock(lock);
    unawaited(_clears.close());
    unawaited(_wakes.close());
    try {
      await _journal?.close();
    } catch (error) {
      throw HostFailure('watches', error);
    }
  }
}
