import 'agent.dart';
import 'dart:io';
import 'continuations.dart';
import 'runtime.dart';
import 'session.dart';
import 'storage.dart';
import 'transcript.dart' show isEffect, Transcript;

/// Per-session access. [open] owns the writer until its awaited close.
abstract interface class SessionRepository {
  Future<List<Json>> history();
  Future<SessionJournal> open({String Function(String)? redact});
}

/// Optional bulk lookup across sibling sessions, scoped by a logical workspace.
/// Update this index in the same commit as each session append.
abstract interface class WorkspaceEffectIndex {
  Future<({String sessionId, String toolCallId})?> unresolvedInWorkspace(
    String workspace, {
    required String excluding,
  });
}

/// Opt in on session leases that protect concurrent workspace writers.
/// Atomically check sibling claims and append the complete batch. The
/// toolStarted row is the claim. Retain it until the corresponding outcome
/// commits, including when a writer loses its lease.
abstract interface class WorkspaceEffectLease implements JournalLease {
  Future<void> appendClaimed(
    String workspace,
    int expectedLength,
    JournalData batch,
  );
}

class _WorkspaceLease implements JournalLease {
  _WorkspaceLease(this.delegate, this.snapshot, this.workspace);
  final JournalLease delegate;
  @override
  final JournalData snapshot;
  String? workspace;

  @override
  Future<void> append(int expectedLength, JournalData batch) {
    final scope = workspace ??= batch.rows
        .map(Transcript.binding)
        .nonNulls
        .firstOrNull;
    if (scope != null &&
        batch.rows.any((e) => e['type'] == 'toolStarted' && isEffect(e))) {
      if (delegate case final WorkspaceEffectLease claims) {
        return claims.appendClaimed(scope, expectedLength, batch);
      }
      throw StateError(
        'Workspace index requires atomic effect claims for writes',
      );
    }
    return delegate.append(expectedLength, batch);
  }

  @override
  Future<void> release() => delegate.release();
}

class FileSessionRepository implements SessionRepository {
  FileSessionRepository(this.directory);
  final Directory directory;
  @override
  Future<List<Json>> history() async =>
      (await Session.historyAsync(directory)).toList();
  @override
  Future<SessionWriter> open({String Function(String)? redact}) =>
      SessionWriter.open(directory, redact: redact);
}

JournalKey _key(String id) => (collection: 'sessions', id: id);

/// Portable session lifecycle. A branch is published in one atomic append.
class Sessions {
  const Sessions(this.store);
  final JournalStore store;

  Future<String> create({
    String? workspace,
    ({String id, int occurrence})? schedule,
    AgentBinding? agent,
  }) {
    if (agent != null && agent.identity['workspace'] != workspace) {
      throw ArgumentError('Agent workspace differs from session.');
    }
    agent?.checkAuthority();
    return _publish([
      {
        'type': 'sessionCreated',
        if (workspace != null) 'workspace': workspace,
        if (agent != null) 'agent': agent.identity,
        if (schedule != null)
          'schedule': {'id': schedule.id, 'occurrence': schedule.occurrence},
      },
    ], const {});
  }

  Future<String> branch(String id, int sequence) async {
    final source = await store.read(_key(id));
    if (source.rows.firstOrNull?['agent'] != null) {
      throw StateError('Named agent sessions cannot be branched.');
    }
    final rows = branchPrefix(
      source.rows,
      id,
      sequence,
      source.rows.firstOrNull?['workspace'],
    );
    final blobs = <String, List<int>>{};
    for (final row in rows) {
      final attempt = row['attemptId'];
      if (source.blobs[attempt] case final List<int> bytes
          when row['continuation']?['format'] == 1) {
        if (Continuations.decode(row['continuation'], bytes) != null)
          blobs[attempt] = bytes;
      }
    }
    return _publish(rows, blobs);
  }

  Future<String> _publish(List<Json> rows, Map<String, List<int>> blobs) async {
    final id = newId();
    final lease = await store.acquire(_key(id));
    try {
      await lease.append(
        0,
        JournalData([
          for (final (index, row) in rows.indexed)
            {
              'schemaVersion': 1,
              ...row,
              'sessionId': id,
              'sequence': index + 1,
            },
        ], blobs: blobs),
      );
      return id;
    } finally {
      await lease.release();
    }
  }

  SessionRepository session(String id) => _Repository(store, id);
}

class _Repository implements SessionRepository, WorkspaceEffectIndex {
  @override
  Future<({String sessionId, String toolCallId})?> unresolvedInWorkspace(
    String workspace, {
    required String excluding,
  }) async {
    if (store case final WorkspaceEffectIndex index) {
      return index.unresolvedInWorkspace(workspace, excluding: excluding);
    }
    return null;
  }

  _Repository(this.store, this.id);
  final JournalStore store;
  final String id;

  List<Json> verify(List<Json> rows) {
    if (rows.firstOrNull?['type'] != 'sessionCreated')
      throw StateError('Unknown session');
    for (final (index, row) in rows.indexed) {
      if (row['sessionId'] != id || row['sequence'] != index + 1)
        throw FormatException('Corrupt journal at sequence ${index + 1}');
    }
    return rows;
  }

  @override
  Future<List<Json>> history() async =>
      verify((await store.read(_key(id))).rows);
  @override
  Future<SessionJournal> open({String Function(String)? redact}) async {
    final lease = await store.acquire(_key(id));
    try {
      final snapshot = lease.snapshot;
      final rows = verify(snapshot.rows);
      final workspace =
          rows.first['workspace'] as String? ??
          rows.map(Transcript.binding).nonNulls.firstOrNull;
      final guarded =
          rows.first['agent'] != null ||
          store is WorkspaceEffectIndex ||
          lease is WorkspaceEffectLease;
      return StoredJournal(
        id,
        JournalBuffer(
          guarded ? _WorkspaceLease(lease, snapshot, workspace) : lease,
        ),
        redact,
      );
    } catch (_) {
      await lease.release();
      rethrow;
    }
  }
}

class StoredJournal extends SessionJournal implements BufferedEventLog {
  StoredJournal(this.sessionId, this.buffer, this.redact, {this.stream});

  /// When several journals share one lease only its owner releases it.
  final List<Json>? stream;
  @override
  final String sessionId;
  @override
  final String Function(String)? redact;
  final JournalBuffer buffer;
  @override
  List<Json> get rows => stream ?? buffer.rows;
  @override
  int get length => rows.length;
  @override
  late final continuations = _Continuations(buffer, redact);
  @override
  void append(Json event) {
    buffer.add(sanitize(event));
    stream?.add(buffer.rows.last);
  }

  @override
  void afterCommit(void Function() notify) => buffer.afterCommit(notify);
  @override
  void appendCheckpointAudit(Json event) => append(event);
  @override
  void syncCheckpointAudit() {} // Run awaits flush before prepare.
  @override
  Future<void> flush() => buffer.flush();
  @override
  Future<void> close() => stream == null ? buffer.close() : flush();
}

class _Continuations extends Continuations {
  _Continuations(this.buffer, super.redact);
  final JournalBuffer buffer;
  @override
  void store(String attempt, List<int> bytes) => buffer.put(attempt, bytes);
  @override
  List<int>? load(String attempt, int size) => buffer.blobs[attempt];
}
