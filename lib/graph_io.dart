/// Single-machine storage and execution for static graphs.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'graph.dart';
import 'memory.dart';
import 'policy_host.dart';
import 'runtime.dart';
import 'session.dart';
import 'session_repository.dart';
import 'storage.dart';
import 'strategy.dart';
import 'src/graph_files.dart';

part 'src/graph_strategy.dart';

typedef GraphWorker = Future<Map<String, String>> Function(GraphWork work);
typedef GraphCheckpoint = Future<void> Function(String point, String? task);

class GraphWork {
  final String task, role, session;
  final int attempt;
  final Map<String, String> inputs, snapshot;
  final String? snapshotDigest, receipt;
  final WorkerMemory? memory;
  final Cancellation cancellation;
  final DateTime? deadline;

  GraphWork._(
    this.task,
    this.role,
    this.session,
    this.attempt,
    this.inputs,
    this.snapshot,
    this.snapshotDigest,
    this.receipt,
    this.memory,
    this.cancellation,
    this.deadline,
  );
}

/// Optional host configuration, pinned to the graph journal on creation.
class GraphMemory {
  final MemoryStore store;
  final bool _byId;
  final String workspace, location;
  final Set<String> writableRoles;
  final HarnessPolicy Function(String role, Directory session)? _filePolicy;
  HarnessPolicy Function(String, Directory) get policyFor => _filePolicy!;
  final HarnessPolicy Function(String role, String session)? _hostPolicy;
  final Future<bool> Function(String task, MemoryApproval approval)? approve;

  GraphMemory(
    this.store,
    Directory workspace,
    Set<String> writableRoles, {
    required HarnessPolicy Function(String, Directory) policyFor,
    this.approve,
  }) : _byId = false,
       _filePolicy = policyFor,
       _hostPolicy = null,
       workspace = workspace.resolveSymbolicLinksSync(),
       location = store.location,
       writableRoles = Set.unmodifiable(writableRoles) {
    if (store.documents != null) throw ArgumentError('Expected file memory');
  }

  GraphMemory.stored(
    this.store,
    this.workspace,
    Set<String> writableRoles, {
    required HarnessPolicy Function(String, String) policyFor,
    this.approve,
  }) : _byId = false,
       _hostPolicy = policyFor,
       _filePolicy = null,
       location = store.location,
       writableRoles = Set.unmodifiable(writableRoles) {
    if (store.documents == null) throw ArgumentError('Expected hosted memory');
  }

  /// Use a worker ID for policy lookup with either graph backend. File
  /// memory requires the canonical workspace directory even on stored graphs.
  GraphMemory.bySessionId(
    this.store,
    this.workspace,
    Set<String> writableRoles, {
    required HarnessPolicy Function(String, String) policyFor,
    this.approve,
  }) : _byId = true,
       _hostPolicy = policyFor,
       _filePolicy = null,
       location = store.location,
       writableRoles = Set.unmodifiable(writableRoles) {
    if (store.documents == null &&
        Directory(workspace).resolveSymbolicLinksSync() != workspace)
      throw ArgumentError('File memory requires a canonical workspace');
  }

  Json get _binding {
    if (store.location != location ||
        store.documents == null &&
            Directory(workspace).resolveSymbolicLinksSync() != workspace) {
      throw const FormatException(
        'Graph memory location changed since configuration',
      );
    }
    return {
      'workspace': workspace,
      'location': location,
      if (store.documents != null) 'backend': 'documents',
      if (_byId) 'policyScope': 'workerId',
      'writableRoles': writableRoles.toList()..sort(),
    };
  }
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
  final Directory? _directory;
  Directory get directory =>
      _directory ?? (throw StateError('Use runPlan with hosted graphs'));
  final JournalStore? storage;
  final GraphPolicy policy;
  final Map<String, GraphWorker> _workers;
  final GraphEffects? effects;
  final GraphCheckpoint? checkpoint;
  final GraphMemory? memory;
  final String? workerBinding;
  final StrategyAuthority? strategyAuthority;
  final AgentStrategy? expectedStrategy;
  final void Function(Json)? onProgress;

  GraphStore(
    Directory directory,
    this.policy,
    Map<String, GraphWorker> workers, {
    this.effects,
    this.checkpoint,
    this.memory,
    this.workerBinding,
    this.strategyAuthority,
    this.expectedStrategy,
    this.onProgress,
  }) : _directory = directory,
       storage = null,
       _workers = Map.unmodifiable(workers) {
    if (memory != null && !memory!._byId && memory!._filePolicy == null)
      throw ArgumentError('Expected file memory');
  }

  GraphStore.stored(
    JournalStore store,
    this.policy,
    Map<String, GraphWorker> workers, {
    this.effects,
    this.checkpoint,
    this.workerBinding,
    this.strategyAuthority,
    this.expectedStrategy,
    this.onProgress,
    this.memory,
  }) : storage = store,
       _directory = null,
       _workers = Map.unmodifiable(workers) {
    if (memory != null && memory!._hostPolicy == null)
      throw ArgumentError('Expected hosted memory');
  }

  Future<Json> runPlan(
    String id,
    Json manifest, {
    Map<String, List<int>> sources = const {},
    String? pauseAfterReceipt,
    Cancellation? cancellation,
  }) async {
    final plan = _plan(manifest);
    if (sources.length != plan.sources.length ||
        !sources.keys.toSet().containsAll(plan.sources.keys)) {
      throw const FormatException('Expected snapshot bytes for every alias');
    }
    var total = 0;
    final captured = <String, Uint8List>{};
    for (final entry in sources.entries) {
      total += entry.value.length;
      if (total > 8 * graphArtifactLimit ||
          entry.value.length > graphArtifactLimit)
        throw const FormatException('Graph snapshot exceeds size limit');
      utf8.decode(entry.value);
      captured[entry.key] = Uint8List.fromList(entry.value);
    }
    return _create(id, plan, captured, pauseAfterReceipt, cancellation);
  }

  Directory _run(String id) =>
      Directory(p.join(directory.path, graphPath(graphId(id))));

  Future<Json> run(
    String id,
    File manifest, {
    String? pauseAfterReceipt,
    Cancellation? cancellation,
  }) async {
    graphId(id);
    final capture = supportsSnapshotCapture
        ? GraphCapture.open(manifest)
        : null;
    final captured = <String, Uint8List>{};
    late final GraphPlan plan;
    try {
      final manifestBytes =
          capture?.read(p.basename(manifest.path), graphArtifactLimit) ??
          _readBytes(manifest, graphArtifactLimit);
      plan = _plan(jsonDecode(utf8.decode(manifestBytes)) as Json);
      if (capture == null && plan.sources.isNotEmpty) {
        throw const FormatException(
          'Secure graph snapshot capture is unavailable',
        );
      }
      var snapshotBytes = 0;
      for (final source in plan.sources.entries) {
        final content = capture!.read(source.value, graphArtifactLimit);
        utf8.decode(
          content,
        ); // Verify the worker text view before creating a run.
        snapshotBytes += content.length;
        if (snapshotBytes > 8 * graphArtifactLimit) {
          throw const FormatException('Graph snapshot exceeds size limit');
        }
        captured[source.key] = content;
      }
    } finally {
      capture?.close();
    }
    return _create(id, plan, captured, pauseAfterReceipt, cancellation);
  }

  Future<Json> _create(
    String id,
    GraphPlan plan,
    Map<String, Uint8List> captured,
    String? pauseAfterReceipt,
    Cancellation? cancellation,
  ) async {
    graphId(id);
    if (pauseAfterReceipt != null &&
        plan.tasks[graphId(pauseAfterReceipt)]?.role.effect == null) {
      throw const FormatException(
        'Pause target must name a graph task with an effect',
      );
    }
    final generation = newId();
    final deadline = plan.timeLimit == null
        ? null
        : DateTime.now().toUtc().add(plan.timeLimit!);
    final registrations = _strategyBinding(plan);
    Json header(_Blobs blobs) {
      return {
        'type': 'graphCreated',
        'run': id,
        'manifest': plan.manifest,
        'planDigest': plan.digest,
        'authority': plan.authority,
        if (deadline != null) 'deadline': deadline.toIso8601String(),
        if (plan.strategy != null) ...{
          'strategyReceiptVersion': 1,
          'strategyAuthority': registrations,
          'strategyAuthorityDigest': _registrationDigest(plan, registrations),
        },
        if (workerBinding != null) 'workerBinding': workerBinding,
        if (memory case final config?) 'memory': config._binding,
        'snapshot': {
          for (final entry in captured.entries)
            entry.key: blobs.stageBytes(entry.value),
        },
      };
    }

    if (storage == null) {
      _initialize(
        _run(id),
        generation,
        (staging) => header(_Blobs(Directory(p.join(staging.path, 'blobs')))),
      );
    }

    return _locked(
      id,
      (execution) => execution.resume(cancellation),
      pauseAfterReceipt: pauseAfterReceipt,
      initialize: (buffer) {
        if (buffer.rows.isNotEmpty)
          throw const FormatException('Graph journal already exists');
        final row = header(_Blobs.stored(buffer));
        StoredJournal(generation, buffer, null).record(row);
      },
    );
  }

  GraphPlan _plan(Json json, {bool opening = false}) {
    final plan = GraphPlan.validate(json, policy);
    if (expectedStrategy != null && expectedStrategy != plan.strategy) {
      throw const FormatException(
        'Selected strategy differs from the graph plan',
      );
    }
    if (opening) return plan;
    for (final task in plan.tasks.values) {
      if ((task.strategy?.mode ?? AgentStrategy.workflow) ==
                  AgentStrategy.workflow &&
              !_workers.containsKey(task.roleName) ||
          task.role.effect != null && effects == null) {
        throw FormatException(
          'Role has no configured executor: ${task.roleName}',
        );
      }
    }
    return plan;
  }

  Json _strategyBinding(GraphPlan plan) => {
    for (final task in plan.tasks.values)
      for (final actor in task.strategy?.actors ?? const <String>{})
        actor:
            strategyAuthority?.revisions[actor] ??
            (throw FormatException('Unregistered strategy member: $actor')),
  };

  static String _registrationDigest(GraphPlan plan, Json registrations) =>
      graphDigest(utf8.encode(graphJson([plan.digest, registrations])));

  Map<String, String> _recordedRegistrations(GraphPlan plan, Json start) {
    if (plan.strategy == null) return const {};
    final registrations = start['strategyAuthority'];
    final actors = {
      for (final task in plan.tasks.values) ...?task.strategy?.actors,
    };
    if (registrations is! Json ||
        registrations.length != actors.length ||
        !registrations.keys.every(actors.contains) ||
        registrations.values.any(
          (revision) => revision is! String || revision.isEmpty,
        ) ||
        start.containsKey('strategyAuthorityDigest') &&
            start['strategyAuthorityDigest'] !=
                _registrationDigest(plan, registrations)) {
      throw const FormatException('Invalid recorded strategy registrations');
    }
    return Map.unmodifiable(registrations.cast<String, String>());
  }

  Future<Json> status(String id) =>
      _locked(id, (execution) async => execution.status());

  Future<Json> resume(String id, {Cancellation? cancellation}) =>
      _locked(id, (execution) => execution.resume(cancellation));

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
    Future<Json> Function(_Execution) action, {
    void Function(JournalBuffer)? initialize,
    String? pauseAfterReceipt,
  }) async {
    graphId(id);
    Directory? dir;
    SessionJournal? writer;
    _GraphStreams? streams;
    try {
      if (storage case final backend?) {
        streams = _GraphStreams(
          await JournalBuffer.acquire(backend, (collection: 'graphs', id: id)),
        );
        if (initialize != null) {
          initialize(streams.buffer);
          await streams.buffer.flush();
        }
        writer = streams.root();
      } else {
        dir = _run(id);
        if (FileSystemEntity.typeSync(dir.path, followLinks: false) !=
            FileSystemEntityType.directory)
          throw const FormatException('Unknown graph run');
        writer = await SessionWriter.open(dir);
      }
      final rows = writer.rows;
      final start = rows.first;
      if (start['type'] != 'graphCreated' || start['run'] != id) {
        throw const FormatException('Invalid graph header');
      }
      final plan = _plan(
        jsonDecode(start['manifest'] as String) as Json,
        opening: true,
      );
      if (plan.digest != start['planDigest']) {
        throw const FormatException('Graph plan differs from recorded digest');
      }
      if (plan.authority != start['authority']) {
        throw const FormatException(
          'Graph role authority changed since admission',
        );
      }
      if (start['workerBinding'] != workerBinding) {
        throw const FormatException(
          'Graph model executor differs from admission',
        );
      }
      if (graphJson(start['memory']) != graphJson(memory?._binding)) {
        throw const FormatException(
          'Graph memory authority changed since admission',
        );
      }
      final deadline = plan.strategy == null
          ? null
          : DateTime.parse(start['deadline'] as String).toUtc();
      final receiptVersion = start['strategyReceiptVersion'];
      if (start.containsKey('strategyReceiptVersion') &&
          (plan.strategy == null ||
              receiptVersion is! int ||
              receiptVersion != 1)) {
        throw const FormatException('Unsupported strategy receipt version');
      }
      final execution = _Execution(
        this,
        id,
        dir,
        streams,
        writer,
        GraphState(plan, writer.sessionId),
        (start['snapshot'] as Json).cast<String, String>(),
        pauseAfterReceipt,
        deadline,
        _recordedRegistrations(plan, start),
        receiptVersion == 1,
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
      execution.verifyWorkers();
      return await action(execution);
    } finally {
      if (streams != null) {
        await streams.buffer.close();
      } else {
        await writer?.close();
      }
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

// A staged worker has at most one JSONL header, which can contain many
// input bindings. Only the record boundary matters, even for a torn header.
bool _onlyStagedHeader(File file) {
  final reader = file.openSync();
  try {
    final buffer = Uint8List(64 * 1024);
    while (true) {
      final size = reader.readIntoSync(buffer);
      if (size == 0) return true;
      final newline = Uint8List.sublistView(buffer, 0, size).indexOf(10);
      if (newline >= 0)
        return newline == size - 1 && reader.readByteSync() == -1;
    }
  } finally {
    reader.closeSync();
  }
}

Uint8List _readBytes(File file, int limit) {
  if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
      FileSystemEntityType.file) {
    throw const FormatException('Expected a regular graph file');
  }
  final reader = file.openSync();
  try {
    final bytes = reader.readSync(limit + 1);
    if (bytes.length > limit)
      throw const FormatException('Graph file exceeds size limit');
    return bytes;
  } finally {
    reader.closeSync();
  }
}

/// Workers and coordinator share a single ordered graph transaction stream.
/// Group once on open so status and replay require no per-worker queries.
class _GraphStreams {
  _GraphStreams(this.buffer);
  final JournalBuffer buffer;
  final histories = <String, List<Json>>{};
  StoredJournal root() {
    if (buffer.rows.isEmpty) throw const FormatException('Unknown graph run');
    final root = buffer.rows.first['sessionId'];
    final admitted = <String>{};
    for (final row in buffer.rows) {
      if (row['sessionId'] == root) {
        if (row['type'] == 'admit') {
          if (row['worker'] == root)
            throw const FormatException('Coordinator cannot be a worker');
          admitted.add(row['worker'] as String);
        }
      } else if (!admitted.contains(row['sessionId'])) {
        throw const FormatException('Worker stream without prior admission');
      }
      final rows = histories.putIfAbsent(row['sessionId'] as String, () => []);
      if (row['sequence'] != rows.length + 1)
        throw const FormatException('Corrupt graph sequence');
      rows.add(row);
    }
    return writer(buffer.rows.first['sessionId']);
  }

  StoredJournal writer(String id) => StoredJournal(
    id,
    buffer,
    null,
    stream: histories.putIfAbsent(id, () => []),
  );
}

class _Blobs {
  final Directory? _directory;
  Directory get directory => _directory!;
  final JournalBuffer? buffer;
  _Blobs(this._directory) : buffer = null;
  _Blobs.stored(this.buffer) : _directory = null;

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

  String stage(String text, {int limit = graphArtifactLimit}) =>
      stageBytes(utf8.encode(text), limit: limit);

  String stageBytes(List<int> bytes, {int limit = graphArtifactLimit}) {
    if (bytes.length > limit)
      throw const FormatException('Graph output exceeds size limit');
    final digest = graphDigest(bytes);
    if (buffer case final data?) {
      if (!data.blobs.containsKey(digest)) data.put(digest, bytes);
      readBytes(digest, length: bytes.length, limit: limit);
      return digest;
    }
    final file = _file(digest);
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
    readBytes(digest, length: bytes.length, limit: limit);
    return digest;
  }

  String read(String digest, {int? length, int limit = graphArtifactLimit}) =>
      utf8.decode(readBytes(digest, length: length, limit: limit));

  Uint8List readBytes(
    String digest, {
    int? length,
    int limit = graphArtifactLimit,
  }) {
    final bytes = buffer == null
        ? _readBytes(_file(digest), limit)
        : Uint8List.fromList(
            buffer!.blobs[digest] ??
                (throw const FormatException('Missing graph blob')),
          );
    if (bytes.length > limit)
      throw const FormatException('Graph blob exceeds limit');
    if ((length != null && length != bytes.length) ||
        graphDigest(bytes) != digest) {
      throw const FormatException('Graph blob content failed verification');
    }
    return bytes;
  }
}

const _aggregateLimit = 32 * graphArtifactLimit;

class _Execution {
  final GraphStore host;
  final String id;
  final Directory? directory;
  final _GraphStreams? streams;
  final SessionJournal journal;
  final GraphState state;
  final Map<String, String> snapshot;
  final String? pauseAfterReceipt;
  final DateTime? deadline;
  final Map<String, String> registrations;
  late final cancellation = Cancellation(
    expired: () => deadline?.isAfter(DateTime.now()) == false,
  );
  final issues = <String, Json>{};
  final _runningTasks = <String>{};
  final _interruptedAnswers = <String, String>{};
  final bool requireReceiptDigest;
  String? get _stopReason {
    if (deadline?.isAfter(DateTime.now()) == false) return 'deadline';
    if (cancellation.cancelled) return 'cancelled';
    return null;
  }

  bool _journalFailed = false;
  late final _Blobs blobs = streams != null
      ? _Blobs.stored(streams!.buffer)
      : _Blobs(Directory(p.join(directory!.path, 'blobs')));

  _Execution(
    this.host,
    this.id,
    this.directory,
    this.streams,
    this.journal,
    this.state,
    this.snapshot,
    this.pauseAfterReceipt,
    this.deadline,
    this.registrations,
    this.requireReceiptDigest,
  );

  GraphPlan get plan => state.plan;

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

  Future<void> point(String point, [String? task]) async {
    await streams?.buffer.flush();
    await host.checkpoint?.call(point, task);
    if (pauseAfterReceipt != null &&
        task == pauseAfterReceipt &&
        point == 'afterReceipt') {
      throw const GraphPause();
    }
  }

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

  void verifyWorkers() {
    if (directory case final root?) {
      // Check the reverse mapping under the coordinator lock. A missing
      // first worker is safe only if no published journal was left behind.
      final admitted = {for (final a in state.admissions.values) a.session};
      final workers = Directory(p.join(root.path, 'workers'));
      final type = FileSystemEntity.typeSync(workers.path, followLinks: false);
      if (type != FileSystemEntityType.notFound) {
        if (type != FileSystemEntityType.directory) {
          throw const FormatException('Invalid graph workers directory');
        }
        for (final entry in workers.listSync(followLinks: false)) {
          final name = p.basename(entry.path);
          if (entry is File &&
              const {'.DS_Store', 'Thumbs.db', 'desktop.ini'}.contains(name))
            continue;
          // Staging can contain a partial header, never a second record.
          if (entry is Directory && name.startsWith('.graph-')) {
            final journal = File(p.join(entry.path, 'events.jsonl'));
            final kind = FileSystemEntity.typeSync(
              journal.path,
              followLinks: false,
            );
            if (kind == FileSystemEntityType.notFound) continue;
            if (kind == FileSystemEntityType.file && _onlyStagedHeader(journal))
              continue;
            throw const FormatException('Unexpected staged worker history');
          }
          if (entry is! Directory || !admitted.contains(name)) {
            throw const FormatException('Worker directory without admission');
          }
        }
      }
    }
    for (final entry in state.admissions.entries) {
      final task = plan.tasks[entry.key]!;
      final rows = _history(task, entry.value);
      if (rows.isEmpty) {
        // A crash between admission and initial worker creation is recoverable.
        if (state.commits.containsKey(entry.key) ||
            state.conflicts.containsKey(entry.key) ||
            entry.value.attempt > 1) {
          throw const FormatException('Missing worker history');
        }
        continue;
      }
      final (input, interruptedOutputs) = _validateWorkerEvents(
        task,
        entry.value,
        rows,
      );
      if (interruptedOutputs != null) {
        _interruptedAnswers[task.id] = graphJson(
          _validateOutputs(task, interruptedOutputs),
        );
      }
      // A durable answer may precede both runFinished and coordinator commit.
      // Verify it now, before an earlier task can dispatch another effect.
      final answer =
          _answer(task, entry.value, rows, validatedInput: input) ??
          _interruptedAnswers[task.id];
      final committed = state.commits[task.id];
      final conflict = state.conflicts[task.id];
      if (committed == null && conflict == null) continue;
      final finish = _turn(rows, 'runFinished', entry.value.attempt);
      if (answer == null || finish == null || finish != rows.last)
        throw const FormatException('Missing terminal worker result');
      final outputs = _decodeOutputs(task, answer);
      for (final output in outputs.entries) {
        final artifact =
            committed?[output.key] ??
            GraphArtifact.read(conflict!['outputs'][output.key] as Json);
        final bytes = utf8.encode(output.value);
        if (bytes.length != artifact.length ||
            graphDigest(bytes) != artifact.digest)
          throw const FormatException(
            'Worker answer differs from graph output',
          );
      }
    }
  }

  // Graph workers use the tool-free, one-request Run path. Only prefixes
  // of that protocol are recoverable. Each retry owns a fresh attempt.
  (String, Map<String, String>?) _validateWorkerEvents(
    GraphTask task,
    GraphAdmission admission,
    List<Json> rows,
  ) {
    final context = _context(task);
    final effect = _effectProgress(task, rows, graphJson(context));
    final input = graphJson({
      ...context,
      if (effect?.receipt != null) 'receipt': effect!.receipt!['outcome'],
    });
    final coordination =
        (task.strategy?.mode ?? AgentStrategy.workflow) ==
            AgentStrategy.workflow
        ? null
        : _Coordination(task, context);
    var stopped = false;
    var finalReceiptVerified = false;
    var attempt = 0;
    String? previous;
    bool answered = false;
    Never invalid() =>
        throw const FormatException('Invalid graph worker event sequence');
    for (final row in rows.skip(1)) {
      final type = row['type'];
      if (_isEffect(type)) {
        if (attempt != 0 || row['runId'] != null) invalid();
        continue;
      }
      if (const {
        'effectKind',
        'key',
        'payload',
        'dispatch',
        'source',
        'outcome',
      }.any(row.containsKey))
        invalid();
      if (type == 'strategyReceipt' || type == 'strategyStopped') {
        if (plan.strategy == null ||
            stopped ||
            previous != 'modelRequested' ||
            row['runId'] != 'attempt-$attempt')
          invalid();
        if (type == 'strategyReceipt') {
          if (coordination == null) invalid();
          finalReceiptVerified = coordination.replay(
            row,
            requireDigest: requireReceiptDigest,
          );
        } else {
          stopped = true;
          if (!const {
            'cancelled',
            'deadline',
            'revoked',
            'unclaimed',
            'reviewExhausted',
            'invalidDecision',
            'failed',
          }.contains(row['reason'])) {
            invalid();
          }
        }
        continue;
      }
      switch (type) {
        case 'runStarted':
          stopped = false;
          if (answered ||
              row['requestId'] != _requestId(task, ++attempt) ||
              row['message'] != input)
            invalid();
        case 'modelRequested':
          if (previous != 'runStarted') invalid();
        case 'modelResponded':
          if (previous != 'modelRequested' ||
              !const {'answer', 'incomplete'}.contains(row['kind']))
            invalid();
          answered = row['kind'] == 'answer';
          if (answered &&
              (stopped ||
                  coordination != null &&
                      (coordination.outputs == null ||
                          graphJson(coordination.outputs) != row['text'])))
            invalid();
        case 'runFinished':
          if (previous != 'modelResponded' && previous != 'modelRequested' ||
              (answered
                  ? row['status'] != 'completed'
                  : !const {'failed', 'incomplete'}.contains(row['status'])))
            invalid();
        default:
          invalid();
      }
      if (row['runId'] != 'attempt-$attempt') invalid();
      previous = type;
    }
    if (attempt < admission.attempt - 1 ||
        answered && attempt != admission.attempt)
      invalid();
    // A stop or incomplete outer response does not undo a final decision
    // that was already accepted and recorded in the current attempt.
    final recoverable =
        attempt == admission.attempt &&
            !answered &&
            const {
              'modelRequested',
              'modelResponded',
              'runFinished',
            }.contains(previous)
        ? coordination?.outputs
        : null;
    if (recoverable != null &&
        !finalReceiptVerified &&
        !state.commits.containsKey(task.id) &&
        !state.conflicts.containsKey(task.id)) {
      // Older completed journals are verified against the answer or artifacts.
      // An unsealed decision alone cannot supply a missing outer answer.
      throw const FormatException(
        'Interrupted final decision has no receipt digest',
      );
    }
    return (input, recoverable);
  }

  void verifyPublished() {
    for (final digest in snapshot.values) {
      blobs.readBytes(digest);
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
      Directory(p.join(directory!.path, 'workers', session));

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
    final List<Json> rows;
    if (streams != null) {
      rows = streams!.histories[admission.session] ?? [];
      if (rows.isEmpty) return [];
    } else {
      final dir = _childDir(admission.session);
      final type = FileSystemEntity.typeSync(dir.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) return [];
      if (type != FileSystemEntityType.directory) {
        throw const FormatException('Invalid graph worker directory');
      }
      rows = Session.history(dir).toList();
    }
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
              entry.$2['sequence'] != entry.$1 + 1 ||
              !_isAdmittedAttempt(entry.$2['runId'], admission.attempt),
        )) {
      throw const FormatException('Graph worker is bound to another task');
    }
    return rows;
  }

  bool _isAdmittedAttempt(Object? runId, int lastAttempt) {
    if (runId == null) return true;
    if (runId is! String || !runId.startsWith('attempt-')) return false;
    final attempt = int.tryParse(runId.substring('attempt-'.length));
    return attempt != null &&
        attempt > 0 &&
        attempt <= lastAttempt &&
        runId == 'attempt-$attempt';
  }

  Json? _turn(List<Json> history, String type, int attempt) => _unique(
    history.where(
      (row) => row['type'] == type && row['runId'] == 'attempt-$attempt',
    ),
  );

  String _requestId(GraphTask task, int attempt) =>
      '${state.run}/${task.id}/attempt-$attempt';

  Json _context(GraphTask task) {
    final snapshots = _snapshotBindings(task);
    final snapshotDigest = _snapshotDigest(snapshots);
    return {
      'inputs': task.bindings.map((key, ref) => MapEntry(key, _artifact(ref))),
      'snapshot': snapshots.map(
        (key, digest) => MapEntry(key, blobs.read(digest)),
      ),
      if (snapshotDigest != null) 'snapshotDigest': snapshotDigest,
    };
  }

  String? _answer(
    GraphTask task,
    GraphAdmission admission,
    List<Json> history, {
    String? validatedInput,
  }) {
    final attempt = admission.attempt;
    final finish = _turn(history, 'runFinished', attempt);
    final response = _turn(history, 'modelResponded', attempt);
    if (response?['kind'] != 'answer') {
      if (finish?['status'] == 'completed') {
        throw const FormatException(
          'Completed graph worker has no terminal answer',
        );
      }
      return null;
    }

    // This worker runs one tool-free turn. The flushed model answer is
    // sufficient to recover if the coordinator died before runFinished.
    final start = _turn(history, 'runStarted', attempt);
    final request = _turn(history, 'modelRequested', attempt);
    final text = response!['text'];
    if (start == null ||
        request == null ||
        text is! String ||
        start['requestId'] != _requestId(task, attempt) ||
        request['sequence'] != (start['sequence'] as int) + 1 ||
        response['sequence'] !=
            (request['sequence'] as int) +
                1 +
                history
                    .where(
                      (row) =>
                          row['runId'] == 'attempt-$attempt' &&
                          row['type'] == 'strategyReceipt',
                    )
                    .length ||
        finish != null &&
            (finish['status'] != 'completed' ||
                finish['answer'] != text ||
                finish['sequence'] != (response['sequence'] as int) + 1)) {
      throw const FormatException(
        'Terminal answer is not bound to this graph worker attempt',
      );
    }

    String boundInput() {
      final context = _context(task);
      final effect = _effectProgress(task, history, graphJson(context));
      final receipt = effect?.receipt;
      if (effect != null &&
          (receipt == null ||
              (receipt['sequence'] as int) >= (start['sequence'] as int))) {
        throw const FormatException(
          'Terminal answer has no preceding effect receipt',
        );
      }
      return graphJson({
        ...context,
        if (receipt != null) 'receipt': receipt['outcome'],
      });
    }

    final message = validatedInput ?? boundInput();
    if (start['message'] != message) {
      throw const FormatException(
        'Terminal answer does not match approved graph input',
      );
    }
    _decodeOutputs(task, text);
    return text;
  }

  Map<String, String> _decodeOutputs(GraphTask task, String answer) {
    final value = jsonDecode(answer);
    if (value is! Json || value.values.any((item) => item is! String)) {
      throw const FormatException('Invalid graph worker answer');
    }
    return _validateOutputs(task, value.cast<String, String>());
  }

  GraphAdmission? _admit(GraphTask task) {
    final previous = state.admissions[task.id];
    if (previous != null) {
      final history = _history(task, previous);
      if (const {'unclaimed', 'reviewExhausted'}.contains(
        _turn(history, 'strategyStopped', previous.attempt)?['reason'],
      ))
        return null;
      final started = _turn(history, 'runStarted', previous.attempt) != null;
      if (!started ||
          _interruptedAnswers.containsKey(task.id) ||
          _answer(task, previous, history) != null)
        return previous;
    }
    if (task.units > plan.budget - state.allocated) {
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

  Future<Json> resume(Cancellation? signal) async {
    final unbind = signal?.onCancel(cancellation.cancel);
    final stopAt = deadline;
    final timer = stopAt == null
        ? null
        : Timer(stopAt.difference(DateTime.now()), cancellation.cancel);
    try {
      return await _resume();
    } finally {
      timer?.cancel();
      unbind?.call();
    }
  }

  Future<Json> _resume() async {
    if (_stopReason == null && state.stopReason == 'cancelled') {
      record({'type': 'strategyResume'});
    }
    final attempted = <String>{};
    while (_stopReason == null) {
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
      await streams?.buffer.flush();
      _runningTasks.addAll(wave.map((item) => item.$1.id));
      host.onProgress?.call(status());
      await Future.wait([
        for (final (task, admission) in wave)
          _execute(
            task,
            admission,
          ).whenComplete(() => _runningTasks.remove(task.id)),
      ]);
    }
    if (_stopReason == null &&
        state.aggregate == null &&
        state.commits.length == plan.tasks.length) {
      final digest = blobs.stage(_aggregate(), limit: _aggregateLimit);
      await point('beforePublication');
      if (_stopReason == null) {
        record({'type': 'publish', 'digest': digest});
        await point('afterPublication');
      }
    }
    final stop = _stopReason;
    if (plan.strategy != null &&
        state.aggregate == null &&
        stop != null &&
        state.stopReason != stop &&
        state.stopReason != 'deadline') {
      record({'type': 'strategyPause', 'reason': stop});
      await streams?.buffer.flush();
    }
    final result = status();
    host.onProgress?.call(result);
    return result;
  }

  Future<void> _execute(GraphTask task, GraphAdmission admission) async {
    final context = _context(task);
    final snapshotDigest = context['snapshotDigest'] as String?;
    final dir = streams == null ? _childDir(admission.session) : null;
    final stored = streams?.writer(admission.session);
    if (_history(task, admission).isEmpty) {
      final header = <String, dynamic>{
        'type': 'sessionCreated',
        'graph': state.run,
        'task': task.id,
        'role': task.roleName,
        'inputs': _inputArtifacts(task),
        if (snapshotDigest != null) 'snapshotDigest': snapshotDigest,
      };
      if (stored != null) {
        stored.record(header);
      } else {
        _initialize(dir!, admission.session, (_) => header);
      }
    }
    final SessionJournal child = stored ?? await SessionWriter.open(dir!);
    try {
      final rows = _history(task, admission);
      String? answer = _answer(task, admission, rows);
      final runId = 'attempt-${admission.attempt}';
      final interruptedAnswer = _interruptedAnswers[task.id];
      if (answer == null && interruptedAnswer != null) {
        if (_stopReason case final reason?) {
          issues[task.id] = {'status': reason};
          return;
        }
        if (_turn(rows, 'runFinished', admission.attempt) == null) {
          final incomplete =
              _turn(rows, 'strategyStopped', admission.attempt) != null ||
              _turn(rows, 'modelResponded', admission.attempt) != null;
          if (!incomplete) {
            child.record({
              'type': 'modelResponded',
              'runId': runId,
              'kind': 'answer',
              'text': interruptedAnswer,
              'recovered': true,
            });
          }
          child.record({
            'type': 'runFinished',
            'runId': runId,
            'status': incomplete ? 'incomplete' : 'completed',
            if (!incomplete) 'answer': interruptedAnswer,
            'recovered': true,
          });
        }
        answer = interruptedAnswer;
      } else if (answer == null) {
        if ((task.strategy?.mode ?? AgentStrategy.workflow) ==
                AgentStrategy.workflow &&
            !host._workers.containsKey(task.roleName)) {
          issues[task.id] = {
            'status': 'failed',
            'reason': 'Workflow worker is unavailable',
          };
          return;
        }
        if (_stopReason case final reason?) {
          issues[task.id] = {'status': reason};
          return;
        }
        final receipt = await _effect(task, child, rows, graphJson(context));
        if (task.role.effect != null && receipt == null) return;
        if (_stopReason case final reason?) {
          issues[task.id] = {'status': reason};
          return;
        }
        var active = true;
        final config = host.memory;
        final inputs = Map<String, String>.unmodifiable(
          context['inputs'] as Map<String, String>,
        );
        final memory = config?.store.graph(
          config.store.documents != null
              ? config.workspace
              : Directory(config.workspace),
          run: state.run,
          task: task.id,
          session: admission.session,
          attempt: admission.attempt,
          role: task.roleName,
          roleRevision: task.role.revision,
          writable: config.writableRoles.contains(task.roleName),
          admitted: {
            for (final binding in task.bindings.entries)
              binding.key: (
                state.commits[binding.value.task]![binding.value.port]!,
                inputs[binding.key]!,
              ),
          },
          active: () => active,
        );
        final work = GraphWork._(
          task.id,
          task.roleName,
          admission.session,
          admission.attempt,
          inputs,
          Map.unmodifiable(context['snapshot'] as Map<String, String>),
          snapshotDigest,
          receipt,
          memory == null
              ? null
              : WorkerMemory(
                  memory,
                  config!._hostPolicy?.call(task.roleName, admission.session) ??
                      config.policyFor(task.roleName, dir!),
                  approve: config.approve == null
                      ? null
                      : (approval) => config.approve!(task.id, approval),
                ),
          cancellation,
          deadline,
        );
        String? stopped;
        final status =
            await Run(
              log: child,
              requestId: _requestId(task, admission.attempt),
              shutdown: () => point('beforeWorkerFinish', task.id),
              maxTurns: 1,
              model: (_, _) async {
                await point('beforeWorker', task.id);
                try {
                  if (_stopReason case final reason?) throw ToolFailure(reason);
                  final outputs = _validateOutputs(
                    task,
                    (task.strategy?.mode ?? AgentStrategy.workflow) ==
                            AgentStrategy.workflow
                        ? await host._workers[task.roleName]!(work)
                        : await _coordinate(task, child, context),
                  );
                  if (_stopReason case final reason?) throw ToolFailure(reason);
                  return Reply.answer(graphJson(outputs));
                } on ToolFailure catch (error) {
                  stopped =
                      _stopReason ??
                      (const {
                            'cancelled',
                            'deadline',
                            'revoked',
                            'unclaimed',
                            'reviewExhausted',
                            'invalidDecision',
                          }.contains(error.reason)
                          ? error.reason
                          : 'failed');
                  if (plan.strategy != null) {
                    child.record({
                      'type': 'strategyStopped',
                      'runId': runId,
                      'reason': stopped,
                    });
                  }
                  return Reply.incomplete('Graph worker stopped: $stopped');
                } on HostFailure {
                  rethrow;
                } on Exception {
                  if (_stopReason case final reason?) {
                    stopped = reason;
                  }
                  return Reply.incomplete(
                    'Worker failed or returned invalid outputs',
                  );
                } finally {
                  active = false;
                }
              },
            ).execute(
              graphJson({...context, if (receipt != null) 'receipt': receipt}),
              runId: runId,
            );
        if (status != 'completed') {
          issues[task.id] = {
            'status': stopped ?? 'failed',
            if (stopped == null) 'reason': 'Worker did not complete',
          };
          return;
        }
        answer = _answer(task, admission, _history(task, admission))!;
        await point('afterChild', task.id);
      } else if (_turn(rows, 'runFinished', admission.attempt) == null) {
        child.record({
          'type': 'runFinished',
          'runId': runId,
          'status': 'completed',
          'answer': answer,
          'recovered': true,
        });
      }
      final outputs = _decodeOutputs(task, answer);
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
      if (_stopReason case final reason?) {
        issues[task.id] = {'status': reason};
        return;
      }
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
      await child.close();
    }
  }

  Future<Map<String, String>> _coordinate(
    GraphTask task,
    SessionJournal child,
    Json context,
  ) async {
    final coordination = _Coordination(task, context);
    for (final row in child.rows) {
      if (row['type'] == 'strategyReceipt') {
        coordination.replay(row, requireDigest: requireReceiptDigest);
      }
    }
    final authority = host.strategyAuthority;
    final attempt = state.admissions[task.id]!.attempt;
    while (coordination.outputs == null) {
      if (_stopReason case final reason?) throw ToolFailure(reason);
      if (coordination.failure case final failure?) throw ToolFailure(failure);
      final actor = coordination.actor;
      if (authority == null ||
          authority.revisions[actor] != registrations[actor]) {
        throw ToolFailure('revoked');
      }
      final scope = Cancellation(
        expired: () => !DateTime.now().isBefore(deadline!),
      );
      final release = cancellation.onCancel(scope.cancel);
      void check() {
        if (!scope.cancelled && !authority.permits(actor)) scope.cancel();
      }

      final changes = authority.changes?.listen(
        (_) => check(),
        onError: (Object error) => scope.cancel(),
      );
      try {
        final request = StrategyRequest(
          task: task.id,
          actor: actor,
          phase: coordination.phase,
          mode: coordination.step.mode,
          data: coordination.data,
          cancellation: scope,
          deadline: deadline!,
          refreshAuthority: check,
        );
        final binding = coordination.bind(request.data);
        void ensureActive({bool refresh = true}) {
          if (refresh) check();
          if (scope.cancelled || _stopReason != null) {
            throw ToolFailure(_stopReason ?? 'revoked');
          }
        }

        ensureActive();
        final result = await authority.execute(request);
        ensureActive();
        final response = jsonDecode(graphJson(result)) as Json;
        try {
          coordination.apply(response);
        } on FormatException {
          throw ToolFailure('invalidDecision');
        }
        final runId = 'attempt-$attempt';
        final digest = coordination.receiptDigest(binding, runId, response);
        ensureActive(refresh: false);
        try {
          child.record({
            'type': 'strategyReceipt',
            'runId': runId,
            ...binding,
            'response': response,
            'receiptDigest': digest,
          });
          await point('afterStrategyReceipt', task.id);
        } catch (error, stack) {
          Error.throwWithStackTrace(
            HostFailure('graphStrategyJournal', error),
            stack,
          );
        }
        host.onProgress?.call(status());
      } on HostFailure {
        rethrow;
      } on Exception {
        if (_stopReason case final reason?) throw ToolFailure(reason);
        if (scope.cancelled) throw ToolFailure('revoked');
        rethrow;
      } finally {
        release();
        await changes?.cancel();
      }
    }
    return coordination.outputs!;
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

  _EffectProgress? _effectProgress(
    GraphTask task,
    List<Json> rows,
    String payload,
  ) {
    final kind = task.role.effect;
    if (kind == null) {
      if (rows.any((row) => _isEffect(row['type'])))
        throw const FormatException(
          'Unexpected effect on a computation worker',
        );
      return null;
    }
    final effect = _EffectProgress(rows, '${state.run}/${task.id}', kind);
    final intent = effect.intent;
    if (intent != null &&
        intent['payload'] != graphDigest(utf8.encode(payload))) {
      throw const FormatException('Effect intent differs from approved input');
    }
    return effect;
  }

  Future<String?> _effect(
    GraphTask task,
    SessionJournal child,
    List<Json> rows,
    String payload,
  ) async {
    final effect = _effectProgress(task, rows, payload);
    if (effect == null) return null;
    final key = '${state.run}/${task.id}';
    final kind = task.role.effect!;
    final digest = graphDigest(utf8.encode(payload));
    final intent = effect.intent;
    if (effect.receipt case final receipt?) return receipt['outcome'] as String;
    final adapter = host.effects;
    if (adapter == null) {
      issues[task.id] = effect.pending
          ? {'status': 'effectUnresolved', 'key': key}
          : {'status': 'failed', 'reason': 'Effect adapter is unavailable'};
      return null;
    }
    final request = GraphEffectRequest(key, payload, kind);
    if (intent == null) {
      child.record({
        'type': 'graphEffectIntent',
        'effectKind': kind.name,
        'key': key,
        'payload': digest,
      });
      await point('beforeDispatch', task.id);
    }
    var dispatch = effect.pendingDispatch ?? effect.dispatches;
    String? receipt;
    if (effect.pending) {
      try {
        receipt = await adapter.recover(request);
      } on IOException {
        issues[task.id] = {'status': 'effectUnresolved', 'key': key};
        return null;
      }
    }
    if (receipt == null && _stopReason != null) {
      issues[task.id] = effect.pending
          ? {'status': 'effectUnresolved', 'key': key}
          : {'status': _stopReason};
      return null;
    }
    if (receipt == null && (!effect.pending || kind == GraphEffectKind.keyed)) {
      child.record({
        'type': 'graphEffectDispatch',
        'effectKind': kind.name,
        'key': key,
        'dispatch': dispatch = effect.dispatches + 1,
      });
      await point('afterDispatchIntent', task.id);
      if (_stopReason case final reason?) {
        child.record({
          'type': 'graphEffectSkipped',
          'effectKind': kind.name,
          'key': key,
          'dispatch': dispatch,
        });
        issues[task.id] = effect.pending
            ? {'status': 'effectUnresolved', 'key': key}
            : {'status': reason};
        return null;
      }
      try {
        receipt = await adapter.dispatch(request);
      } on IOException {
        // The adapter may have performed the effect before losing its reply.
      }
      if (receipt != null) await point('afterEffect', task.id);
    }
    if (receipt == null) {
      issues[task.id] = {'status': 'effectUnresolved', 'key': key};
      return null;
    }
    _recordOutcome(child, key, kind, dispatch, receipt);
    await point('afterReceipt', task.id);
    return receipt;
  }

  void _recordOutcome(
    SessionJournal child,
    String key,
    GraphEffectKind kind,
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
      'effectKind': kind.name,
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
      if (!effect.pending || dispatch != effect.pendingDispatch) {
        throw const FormatException(
          'Effect dispatch does not match pending intent',
        );
      }
      final SessionJournal writer =
          streams?.writer(admission.session) ??
          await SessionWriter.open(_childDir(admission.session));
      try {
        _recordOutcome(
          writer,
          key,
          task.role.effect!,
          dispatch,
          outcome,
          noEffect: noEffect,
          source: 'operator',
        );
      } finally {
        await writer.close();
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
        admission != null &&
        (_interruptedAnswers.containsKey(task.id) ||
            _answer(task, admission, rows) != null);
    if ((admission == null || start && !finished) &&
        task.units > plan.budget - state.allocated)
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
    if (plan.strategy != null) 'strategy': plan.strategy!.name,
    if (deadline != null) 'deadline': deadline!.toIso8601String(),
    if (state.aggregate == null)
      if ((_stopReason ?? state.stopReason) case final reason?)
        'stopReason': reason,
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
    final stop = admission == null
        ? null
        : _turn(rows, 'strategyStopped', admission.attempt)?['reason'];
    final idle = _idleStatus(task, admission, rows);
    return {
      'role': task.roleName,
      if (task.strategy case final strategy?) 'strategy': strategy.mode.name,
      if (task.strategy != null)
        'decisions': [
          for (final row in rows)
            if (row['type'] == 'strategyReceipt')
              {
                'actor': row['actor'],
                'phase': row['phase'],
                'action': (row['response'] as Json)['action'],
              },
        ],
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
      if (effect != null && effect.skipped != 0)
        'skippedDispatches': effect.skipped,
      if (effect?.pendingDispatch case final dispatch?)
        'pendingDispatch': dispatch,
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
      else if (_runningTasks.contains(task.id))
        'status': 'running'
      else if (effect?.pending == true) ...{
        'status': 'effectUnresolved',
        'key': key,
      } else
        'status':
            idle == 'budget' &&
                !const {'unclaimed', 'reviewExhausted'}.contains(stop)
            ? idle
            : stop ?? idle,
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

bool _isEffect(Object? type) =>
    type is String && type.startsWith('graphEffect');

class _EffectProgress {
  Json? intent, receipt;
  int dispatches = 0, skipped = 0;
  int? pendingDispatch;
  bool get pending => pendingDispatch != null;
  final resolutions = <int, Json>{};

  _EffectProgress(List<Json> rows, String key, GraphEffectKind kind) {
    const types = {
      'graphEffectIntent',
      'graphEffectDispatch',
      'graphEffectSkipped',
      'graphEffectReceipt',
      'graphEffectCleared',
    };
    int? previousPending;
    Object? previousType;
    for (final row in rows) {
      final type = row['type'];
      if (!_isEffect(type)) {
        previousType = type;
        if (row['type'] == 'runStarted' && receipt == null)
          throw const FormatException(
            'Worker started before its effect receipt',
          );
        continue;
      }
      // Older journals bind the kind through the pinned role authority.
      if (!types.contains(type) ||
          row['key'] != key ||
          receipt != null ||
          row.containsKey('effectKind') && row['effectKind'] != kind.name) {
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
          previousPending = pendingDispatch;
          pendingDispatch = ++dispatches;
        case 'graphEffectSkipped':
          if (previousType != 'graphEffectDispatch' ||
              row['dispatch'] != pendingDispatch) {
            throw const FormatException('Invalid skipped dispatch');
          }
          pendingDispatch = previousPending;
          skipped++;
        case 'graphEffectCleared':
        case 'graphEffectReceipt':
          if (!pending ||
              row['dispatch'] != pendingDispatch ||
              row['outcome'] is! String ||
              (row['outcome'] as String).trim().isEmpty ||
              utf8.encode(row['outcome']).length > graphArtifactLimit ||
              !['operator', 'adapter'].contains(row['source']) ||
              row['source'] == 'operator' &&
                  kind != GraphEffectKind.unqueryable ||
              type == 'graphEffectCleared' && row['source'] != 'operator') {
            throw const FormatException('Invalid effect resolution');
          }
          resolutions[pendingDispatch!] = row;
          pendingDispatch = null;
          if (type == 'graphEffectReceipt') receipt = row;
      }
      previousType = type;
    }
  }
}
