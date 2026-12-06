/// Single-machine storage and execution for static graphs.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'graph.dart';
import 'runtime.dart';
import 'session.dart';

typedef GraphWorker = Future<Map<String, String>> Function(GraphWork work);
typedef GraphCheckpoint = Future<void> Function(String point, String? task);

class GraphWork {
  final String task, role, session;
  final int attempt;
  final Map<String, String> inputs, snapshot;
  final String? snapshotDigest, receipt;

  GraphWork._(
    this.task,
    this.role,
    this.session,
    this.attempt,
    this.inputs,
    this.snapshot,
    this.snapshotDigest,
    this.receipt,
  );
}

class GraphEffectRequest {
  final String key, payload;
  final GraphEffectKind kind;
  GraphEffectRequest(this.key, this.payload, this.kind);
}

/// A keyed adapter must deduplicate the effect and any associated charge for
/// the same key and payload, even if the first invocation is still in flight.
/// A recovered receipt must attest to precisely that key and payload.
abstract interface class GraphEffects {
  Future<String?> recover(GraphEffectRequest request);
  Future<String> dispatch(GraphEffectRequest request);
}

class GraphPause implements Exception {
  const GraphPause();
}

class GraphStore {
  final Directory directory;
  final GraphPolicy policy;
  final Map<String, GraphWorker> _workers;
  final GraphEffects? effects;
  final GraphCheckpoint? checkpoint;

  GraphStore(
    this.directory,
    this.policy,
    Map<String, GraphWorker> workers, {
    this.effects,
    this.checkpoint,
  }) : _workers = Map.unmodifiable(workers);

  Directory _run(String id) =>
      Directory(p.join(directory.path, graphPath(graphId(id))));

  Future<Json> run(String id, File manifest) async {
    final dir = _run(id);
    final plan = _plan(
      jsonDecode(_readText(manifest, graphArtifactLimit)) as Json,
    );
    final root = manifest.parent.resolveSymbolicLinksSync();
    final captured = <String, String>{};
    var snapshotBytes = 0;
    for (final source in plan.sources.entries) {
      var path = root;
      final components = source.value.split('/');
      for (final (index, part) in components.indexed) {
        path = p.join(path, part);
        final expected = index == components.length - 1
            ? FileSystemEntityType.file
            : FileSystemEntityType.directory;
        if (FileSystemEntity.typeSync(path, followLinks: false) != expected) {
          throw FormatException(
            'Snapshot source must be a regular file: ${source.value}',
          );
        }
      }
      final file = File(path);
      if (!p.isWithin(root, file.resolveSymbolicLinksSync())) {
        throw const FormatException(
          'Snapshot source escapes manifest directory',
        );
      }
      final content = _readText(file, graphArtifactLimit);
      snapshotBytes += utf8.encode(content).length;
      if (snapshotBytes > 8 * graphArtifactLimit) {
        throw const FormatException('Graph snapshot exceeds size limit');
      }
      captured[source.key] = content;
    }
    final generation = newId();
    _initialize(dir, generation, (staging) {
      final blobs = _Blobs(Directory(p.join(staging.path, 'blobs')));
      return {
        'type': 'graphCreated',
        'run': id,
        'manifest': plan.manifest,
        'planDigest': plan.digest,
        'authority': plan.authority,
        'snapshot': {
          for (final entry in captured.entries)
            entry.key: blobs.stage(entry.value),
        },
      };
    });
    return resume(id);
  }

  GraphPlan _plan(Json json) {
    final plan = GraphPlan.validate(json, policy);
    for (final task in plan.tasks.values) {
      if (!_workers.containsKey(task.roleName) ||
          task.role.effect != null && effects == null) {
        throw FormatException(
          'Role has no configured executor: ${task.roleName}',
        );
      }
    }
    return plan;
  }

  Future<Json> status(String id) =>
      _locked(id, (execution) async => execution.status());

  Future<Json> resume(String id) =>
      _locked(id, (execution) => execution.resume());

  /// An operator establishes the outcome of a particular external dispatch.
  Future<Json> resolve(
    String id,
    String task,
    String key, {
    required int dispatch,
    required String outcome,
    bool noEffect = false,
  }) => _locked(
    id,
    (execution) => execution.resolve(
      graphId(task),
      key,
      dispatch,
      outcome,
      noEffect: noEffect,
    ),
  );

  Future<Json> _locked(
    String id,
    Future<Json> Function(_Execution) action,
  ) async {
    final dir = _run(id);
    if (FileSystemEntity.typeSync(dir.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw const FormatException('Unknown graph run');
    }
    final writer = await SessionWriter.open(dir);
    try {
      final rows = Session.history(dir).toList();
      final start = rows.first;
      if (start['type'] != 'graphCreated' || start['run'] != id) {
        throw const FormatException('Invalid graph header');
      }
      final plan = _plan(jsonDecode(start['manifest'] as String) as Json);
      if (plan.digest != start['planDigest']) {
        throw const FormatException('Graph plan differs from recorded digest');
      }
      if (plan.authority != start['authority']) {
        throw const FormatException(
          'Graph role authority changed since admission',
        );
      }
      final execution = _Execution(
        this,
        dir,
        writer,
        GraphState(plan, writer.sessionId),
        (start['snapshot'] as Json).cast<String, String>(),
      );
      if (execution.snapshot.keys
              .toSet()
              .difference(plan.sources.keys.toSet())
              .isNotEmpty ||
          execution.snapshot.length != plan.sources.length) {
        throw const FormatException('Invalid snapshot manifest');
      }
      for (final row in rows.skip(1)) {
        execution.state.apply(row);
      }
      execution.verifyPublished();
      return await action(execution);
    } finally {
      writer.close();
    }
  }
}

/// Prepare a complete, flushed journal in a same-parent directory before a
/// single rename publishes it. An existing run is always nonempty.
void _initialize(Directory dir, String id, Json Function(Directory) header) {
  dir.parent.createSync(recursive: true);
  if (FileSystemEntity.typeSync(dir.path, followLinks: false) !=
      FileSystemEntityType.notFound) {
    throw const FormatException('Graph journal already exists');
  }
  final staging = dir.parent.createTempSync('.graph-');
  try {
    final record = header(staging);
    File(p.join(staging.path, 'events.jsonl')).writeAsStringSync(
      '${jsonEncode({...record, 'schemaVersion': 1, 'sequence': 1, 'sessionId': id})}\n',
      flush: true,
    );
    staging.renameSync(dir.path);
  } finally {
    if (staging.existsSync()) staging.deleteSync(recursive: true);
  }
}

String _readText(File file, int limit) {
  if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
      FileSystemEntityType.file) {
    throw const FormatException('Expected a regular graph file');
  }
  final reader = file.openSync();
  try {
    final bytes = reader.readSync(limit + 1);
    if (bytes.length > limit)
      throw const FormatException('Graph file exceeds size limit');
    return utf8.decode(bytes);
  } finally {
    reader.closeSync();
  }
}

class _Blobs {
  final Directory directory;
  _Blobs(this.directory);

  File _file(String digest) {
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(digest)) {
      throw const FormatException('Invalid graph blob digest');
    }
    final type = FileSystemEntity.typeSync(directory.path, followLinks: false);
    if (type != FileSystemEntityType.directory &&
        type != FileSystemEntityType.notFound) {
      throw const FormatException('Invalid graph blob directory');
    }
    return File(p.join(directory.path, digest));
  }

  String stage(String text, {int limit = graphArtifactLimit}) {
    final bytes = utf8.encode(text);
    if (bytes.length > limit)
      throw const FormatException('Graph output exceeds size limit');
    final digest = graphDigest(bytes), file = _file(digest);
    if (FileSystemEntity.typeSync(file.path, followLinks: false) ==
        FileSystemEntityType.notFound) {
      directory.createSync();
      final temp = File(p.join(directory.path, '.${newId()}.tmp'));
      try {
        temp.writeAsBytesSync(bytes, flush: true);
        temp.renameSync(file.path);
      } finally {
        if (temp.existsSync()) temp.deleteSync();
      }
    }
    read(digest, length: bytes.length, limit: limit);
    return digest;
  }

  String read(String digest, {int? length, int limit = graphArtifactLimit}) {
    final text = _readText(_file(digest), limit);
    final bytes = utf8.encode(text);
    if ((length != null && length != bytes.length) ||
        graphDigest(bytes) != digest) {
      throw const FormatException('Graph blob content failed verification');
    }
    return text;
  }
}

const _aggregateLimit = 32 * graphArtifactLimit;

class _Execution {
  final GraphStore host;
  final Directory directory;
  final SessionWriter journal;
  final GraphState state;
  final Map<String, String> snapshot;
  final issues = <String, Json>{};
  bool _journalFailed = false;
  late final _Blobs blobs = _Blobs(Directory(p.join(directory.path, 'blobs')));

  _Execution(
    this.host,
    this.directory,
    this.journal,
    this.state,
    this.snapshot,
  );

  GraphPlan get plan => state.plan;
  String get id => p.basename(directory.path);

  void record(Json row) {
    if (_journalFailed) throw StateError('Graph journal needs recovery');
    state.apply(row);
    try {
      journal.record(row);
    } catch (_) {
      _journalFailed = true;
      rethrow;
    }
  }

  Future<void> point(String point, [String? task]) async =>
      await host.checkpoint?.call(point, task);

  String _artifact(GraphRef ref) {
    final artifact = state.commits[ref.task]![ref.port]!;
    artifact.verify(
      state.run,
      plan.tasks[ref.task]!,
      state.sessionFor(ref.task)!,
      ref.port,
    );
    return blobs.read(artifact.digest, length: artifact.length);
  }

  String _aggregate() => graphJson([
    for (final ref in plan.aggregate)
      {'task': ref.task, 'port': ref.port, 'value': _artifact(ref)},
  ]);

  void verifyPublished() {
    for (final digest in snapshot.values) {
      blobs.read(digest);
    }
    for (final artifacts in state.commits.values) {
      for (final artifact in artifacts.values) {
        blobs.read(artifact.digest, length: artifact.length);
      }
    }
    for (final conflict in state.conflicts.values) {
      for (final record in (conflict['outputs'] as Json).values) {
        final artifact = GraphArtifact.read(record as Json);
        blobs.read(artifact.digest, length: artifact.length);
      }
    }
    if (state.aggregate case final digest?) {
      if (blobs.read(digest, limit: _aggregateLimit) != _aggregate()) {
        throw const FormatException(
          'Aggregate content differs from committed results',
        );
      }
    }
  }

  Directory _childDir(String session) =>
      Directory(p.join(directory.path, 'workers', session));

  Json _inputArtifacts(GraphTask task) => {
    for (final binding in task.bindings.entries)
      binding.key:
          state.commits[binding.value.task]![binding.value.port]!.record,
  };

  Map<String, String> _snapshotBindings(GraphTask task) => {
    for (final alias in task.snapshot) alias: snapshot[alias]!,
  };

  String? _snapshotDigest(Map<String, String> bindings) =>
      bindings.isEmpty ? null : graphDigest(utf8.encode(graphJson(bindings)));

  List<Json> _history(GraphTask task, GraphAdmission admission) {
    final dir = _childDir(admission.session);
    final type = FileSystemEntity.typeSync(dir.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return [];
    if (type != FileSystemEntityType.directory) {
      throw const FormatException('Invalid graph worker directory');
    }
    final rows = Session.history(dir).toList();
    if (rows.firstOrNull?['type'] != 'sessionCreated' ||
        rows.first['graph'] != state.run ||
        rows.first['task'] != task.id ||
        rows.first['role'] != task.roleName ||
        graphJson(rows.first['inputs']) != graphJson(_inputArtifacts(task)) ||
        rows.first['snapshotDigest'] !=
            _snapshotDigest(_snapshotBindings(task)) ||
        rows.indexed.any(
          (entry) =>
              entry.$2['sessionId'] != admission.session ||
              entry.$2['sequence'] != entry.$1 + 1,
        )) {
      throw const FormatException('Graph worker is bound to another task');
    }
    return rows;
  }

  Json? _turn(List<Json> history, String type, int attempt) => _unique(
    history.where(
      (row) => row['type'] == type && row['runId'] == 'attempt-$attempt',
    ),
  );

  String? _answer(List<Json> history, int attempt) {
    final finish = _turn(history, 'runFinished', attempt);
    return finish?['status'] == 'completed'
        ? finish!['answer'] as String
        : null;
  }

  GraphAdmission? _admit(GraphTask task) {
    final previous = state.admissions[task.id];
    if (previous != null) {
      final history = _history(task, previous);
      final started = _turn(history, 'runStarted', previous.attempt) != null;
      if (!started || _answer(history, previous.attempt) != null)
        return previous;
    }
    if (task.role.units > plan.budget - state.allocated) {
      issues[task.id] = {'status': 'budget'};
      return null;
    }
    record({
      'type': 'admit',
      'task': task.id,
      'worker': previous?.session ?? newId(),
      'attempt': (previous?.attempt ?? 0) + 1,
      'bases':
          previous?.bases ??
          {
            for (final target in task.writes.keys)
              target: state.versions[target],
          },
    });
    return state.admissions[task.id]!;
  }

  Future<Json> resume() async {
    final attempted = <String>{};
    while (true) {
      final wave = <(GraphTask, GraphAdmission)>[];
      for (final task in plan.tasks.values) {
        if (attempted.contains(task.id) ||
            state.commits.containsKey(task.id) ||
            state.conflicts.containsKey(task.id) ||
            !state.commits.keys.toSet().containsAll(task.dependencies))
          continue;
        attempted.add(task.id);
        final admission = _admit(task);
        if (admission != null) wave.add((task, admission));
        if (wave.length == plan.parallel) break;
      }
      if (wave.isEmpty) break;
      await Future.wait([
        for (final (task, admission) in wave) _execute(task, admission),
      ]);
    }
    if (state.aggregate == null && state.commits.length == plan.tasks.length) {
      final digest = blobs.stage(_aggregate(), limit: _aggregateLimit);
      await point('beforePublication');
      record({'type': 'publish', 'digest': digest});
      await point('afterPublication');
    }
    return status();
  }

  Future<void> _execute(GraphTask task, GraphAdmission admission) async {
    final snapshots = _snapshotBindings(task);
    final snapshotDigest = _snapshotDigest(snapshots);
    final context = {
      'inputs': task.bindings.map((key, ref) => MapEntry(key, _artifact(ref))),
      'snapshot': snapshots.map(
        (key, digest) => MapEntry(key, blobs.read(digest)),
      ),
      if (snapshotDigest != null) 'snapshotDigest': snapshotDigest,
    };
    final dir = _childDir(admission.session);
    if (_history(task, admission).isEmpty) {
      _initialize(
        dir,
        admission.session,
        (_) => {
          'type': 'sessionCreated',
          'graph': state.run,
          'task': task.id,
          'role': task.roleName,
          'inputs': _inputArtifacts(task),
          if (snapshotDigest != null) 'snapshotDigest': snapshotDigest,
        },
      );
    }
    final child = await SessionWriter.open(dir);
    try {
      final rows = _history(task, admission);
      String? answer = _answer(rows, admission.attempt);
      if (answer == null) {
        final receipt = await _effect(task, child, rows, graphJson(context));
        if (task.role.effect != null && receipt == null) return;
        final work = GraphWork._(
          task.id,
          task.roleName,
          admission.session,
          admission.attempt,
          Map.unmodifiable(context['inputs'] as Map<String, String>),
          Map.unmodifiable(context['snapshot'] as Map<String, String>),
          snapshotDigest,
          receipt,
        );
        final runId = 'attempt-${admission.attempt}';
        final status =
            await Run(
              log: child,
              requestId: '${state.run}/${task.id}/$runId',
              maxTurns: 1,
              model: (_, _) async {
                await point('beforeWorker', task.id);
                try {
                  final outputs = _validateOutputs(
                    task,
                    await host._workers[task.roleName]!(work),
                  );
                  return Reply.answer(graphJson(outputs));
                } on Exception {
                  return Reply.incomplete(
                    'Worker failed or returned invalid outputs',
                  );
                }
              },
            ).execute(
              graphJson({...context, if (receipt != null) 'receipt': receipt}),
              runId: runId,
            );
        if (status != 'completed') {
          issues[task.id] = {
            'status': 'failed',
            'reason': 'Worker did not complete',
          };
          return;
        }
        answer = _answer(_history(task, admission), admission.attempt)!;
        await point('afterChild', task.id);
      }
      final outputs = _validateOutputs(
        task,
        (jsonDecode(answer) as Json).cast<String, String>(),
      );
      final artifacts = {
        for (final entry in outputs.entries)
          entry.key: GraphArtifact(
            state.run,
            task.id,
            child.sessionId,
            entry.key,
            task.role.outputs[entry.key]!.type,
            blobs.stage(entry.value),
            utf8.encode(entry.value).length,
          ),
      };
      await point('afterBlob', task.id);
      final stale = {
        for (final entry in task.writes.entries)
          if (state.versions[entry.key] != admission.bases[entry.key])
            entry.key: {
              'expected': admission.bases[entry.key],
              'current': state.versions[entry.key],
              'proposed': artifacts[entry.value]!.digest,
            },
      };
      record({
        'type': stale.isEmpty ? 'commit' : 'conflict',
        'task': task.id,
        'attempt': admission.attempt,
        'outputs': artifacts.map(
          (key, artifact) => MapEntry(key, artifact.record),
        ),
        if (stale.isNotEmpty) 'targets': stale,
      });
      await point('afterCommit', task.id);
    } on GraphPause {
      issues[task.id] = {'status': 'interrupted'};
    } finally {
      child.close();
    }
  }

  Map<String, String> _validateOutputs(
    GraphTask task,
    Map<String, String> outputs,
  ) {
    if (outputs.length != task.role.outputs.length ||
        !outputs.keys.every(task.role.outputs.containsKey) ||
        outputs.values.any((value) {
          final bytes = utf8.encode(value);
          return bytes.length > graphOutputLimit || utf8.decode(bytes) != value;
        })) {
      throw const FormatException('Invalid task outputs');
    }
    return outputs;
  }

  Future<String?> _effect(
    GraphTask task,
    SessionWriter child,
    List<Json> rows,
    String payload,
  ) async {
    final kind = task.role.effect;
    if (kind == null) return null;
    final key = '${state.run}/${task.id}';
    final digest = graphDigest(utf8.encode(payload));
    final effect = _EffectProgress(rows, key, kind);
    final intent = effect.intent;
    if (intent != null && intent['payload'] != digest) {
      throw const FormatException('Effect intent differs from approved input');
    }
    if (effect.receipt case final receipt?) return receipt['outcome'] as String;
    final request = GraphEffectRequest(key, payload, kind);
    if (intent == null) {
      child.record({
        'type': 'graphEffectIntent',
        'key': key,
        'payload': digest,
      });
      await point('beforeDispatch', task.id);
    }
    var dispatch = effect.dispatches;
    String? receipt;
    if (effect.pending) {
      try {
        receipt = await host.effects!.recover(request);
      } on IOException {
        issues[task.id] = {'status': 'effectUnresolved', 'key': key};
        return null;
      }
    }
    if (receipt == null && (!effect.pending || kind == GraphEffectKind.keyed)) {
      child.record({
        'type': 'graphEffectDispatch',
        'key': key,
        'dispatch': ++dispatch,
      });
      await point('afterDispatchIntent', task.id);
      try {
        receipt = await host.effects!.dispatch(request);
      } on IOException {
        // The adapter may have performed the effect before losing its reply.
      }
      if (receipt != null) await point('afterEffect', task.id);
    }
    if (receipt == null) {
      issues[task.id] = {'status': 'effectUnresolved', 'key': key};
      return null;
    }
    _recordOutcome(child, key, dispatch, receipt);
    await point('afterReceipt', task.id);
    return receipt;
  }

  void _recordOutcome(
    SessionWriter child,
    String key,
    int dispatch,
    String outcome, {
    bool noEffect = false,
    String source = 'adapter',
  }) {
    if (outcome.trim().isEmpty ||
        utf8.encode(outcome).length > graphArtifactLimit) {
      throw const FormatException('Invalid effect outcome');
    }
    child.record({
      'type': noEffect ? 'graphEffectCleared' : 'graphEffectReceipt',
      'key': key,
      'dispatch': dispatch,
      'outcome': outcome,
      'source': source,
    });
  }

  Future<Json> resolve(
    String taskId,
    String key,
    int dispatch,
    String outcome, {
    required bool noEffect,
  }) async {
    final task = plan.tasks[taskId], admission = state.admissions[taskId];
    if (task == null ||
        admission == null ||
        task.role.effect != GraphEffectKind.unqueryable ||
        key != '${state.run}/$taskId') {
      throw const FormatException('Expected an unresolved unqueryable effect');
    }
    final effect = _EffectProgress(
      _history(task, admission),
      key,
      task.role.effect!,
    );
    final old = effect.resolutions[dispatch];
    if (old != null) {
      final type = noEffect ? 'graphEffectCleared' : 'graphEffectReceipt';
      if (old['type'] != type || old['outcome'] != outcome) {
        throw const FormatException('Effect dispatch already resolved');
      }
    } else {
      if (!effect.pending || dispatch != effect.dispatches) {
        throw const FormatException(
          'Effect dispatch does not match pending intent',
        );
      }
      final writer = await SessionWriter.open(_childDir(admission.session));
      try {
        _recordOutcome(
          writer,
          key,
          dispatch,
          outcome,
          noEffect: noEffect,
          source: 'operator',
        );
      } finally {
        writer.close();
      }
    }
    return status();
  }

  String _idleStatus(
    GraphTask task,
    GraphAdmission? admission,
    List<Json> rows,
  ) {
    if (!state.commits.keys.toSet().containsAll(task.dependencies))
      return 'pending';
    final start =
        admission != null &&
        _turn(rows, 'runStarted', admission.attempt) != null;
    final finished =
        admission != null && _answer(rows, admission.attempt) != null;
    if ((admission == null || start && !finished) &&
        task.role.units > plan.budget - state.allocated)
      return 'budget';
    if (admission == null) return 'pending';
    if (start &&
        !finished &&
        _turn(rows, 'runFinished', admission.attempt) != null) {
      return 'failed';
    }
    return 'interrupted';
  }

  Json status() => {
    'id': id,
    'run': state.run,
    'state': state.aggregate != null ? 'completed' : 'incomplete',
    'authority': plan.authority,
    'planDigest': plan.digest,
    'budget': {
      'limit': plan.budget,
      'charged': state.allocated - state.reserved,
      'reserved': state.reserved,
    },
    'versions': state.versions,
    'tasks': {for (final task in plan.tasks.values) task.id: _taskStatus(task)},
    if (state.aggregate case final digest?) ...{
      'digest': digest,
      'aggregate': jsonDecode(blobs.read(digest, limit: _aggregateLimit)),
    },
  };

  Json _taskStatus(GraphTask task) {
    final admission = state.admissions[task.id];
    final rows = admission == null ? <Json>[] : _history(task, admission);
    final committed = state.commits[task.id],
        conflict = state.conflicts[task.id];
    final key = '${state.run}/${task.id}';
    final kind = task.role.effect;
    final effect = kind == null ? null : _EffectProgress(rows, key, kind);
    final receipt = effect?.receipt;
    return {
      'role': task.roleName,
      if (admission != null) ...{
        'session': admission.session,
        'attempt': admission.attempt,
      },
      if (rows.firstOrNull case final start?) ...{
        'approvedInputs': start['inputs'],
        if (start['snapshotDigest'] != null)
          'snapshotDigest': start['snapshotDigest'],
      },
      'dispatches': effect?.dispatches ?? 0,
      if (receipt != null) 'receiptSource': receipt['source'],
      if (committed != null) ...{
        'status': 'committed',
        'outputs': committed.map(
          (port, artifact) => MapEntry(port, artifact.record),
        ),
      } else if (conflict != null) ...{
        'status': 'conflict',
        'targets': conflict['targets'],
        'outputs': conflict['outputs'],
      } else if (issues[task.id] case final issue?)
        ...issue
      else if (effect?.pending == true) ...{
        'status': 'effectUnresolved',
        'key': key,
      } else
        'status': _idleStatus(task, admission, rows),
    };
  }
}

Json? _unique(Iterable<Json> events) {
  final rows = events.iterator;
  if (!rows.moveNext()) return null;
  final result = rows.current;
  if (rows.moveNext())
    throw const FormatException('Duplicate worker journal event');
  return result;
}

class _EffectProgress {
  Json? intent, receipt;
  int dispatches = 0;
  bool pending = false;
  final resolutions = <int, Json>{};

  _EffectProgress(List<Json> rows, String key, GraphEffectKind kind) {
    const types = {
      'graphEffectIntent',
      'graphEffectDispatch',
      'graphEffectReceipt',
      'graphEffectCleared',
    };
    for (final row in rows) {
      final type = row['type'];
      if (!types.contains(type)) continue;
      if (row['key'] != key || receipt != null) {
        throw const FormatException('Invalid effect journal binding');
      }
      switch (type) {
        case 'graphEffectIntent':
          if (intent != null)
            throw const FormatException('Duplicate effect intent');
          intent = row;
        case 'graphEffectDispatch':
          if (intent == null ||
              row['dispatch'] != dispatches + 1 ||
              pending && kind != GraphEffectKind.keyed) {
            throw const FormatException('Invalid effect dispatch');
          }
          dispatches++;
          pending = true;
        case 'graphEffectCleared':
        case 'graphEffectReceipt':
          if (!pending ||
              row['dispatch'] != dispatches ||
              row['outcome'] is! String ||
              type == 'graphEffectCleared' && row['source'] != 'operator') {
            throw const FormatException('Invalid effect resolution');
          }
          pending = false;
          resolutions[dispatches] = row;
          if (type == 'graphEffectReceipt') receipt = row;
      }
    }
  }
}
