import 'agent.dart';
import 'dart:io';
import 'continuations.dart';
import 'runtime.dart';
import 'session.dart';
import 'storage.dart';
import 'transcript.dart' show externalEffectCapability, isEffect, Transcript;

/// Per-session access. [open] owns the writer until its awaited close.
abstract interface class SessionRepository {
  Future<List<Json>> history();
  Future<SessionJournal> open({String Function(String)? redact});
}

class UnknownEffect implements Exception {
  final String session, call;
  UnknownEffect(this.session, this.call);
  @override
  String toString() =>
      'Unresolved effect $call blocks session $session; run resolve';
}

/// A sibling holds the workspace claim. No sibling identity is disclosed.
final class WorkspaceEffectConflict implements Exception {
  const WorkspaceEffectConflict();
  @override
  String toString() =>
      'An unresolved external effect blocks this workspace. Contact the workspace operator.';
}

/// Optional bulk lookup across sibling sessions, scoped by a logical workspace.
/// Update this index in the same commit as each session append.
abstract interface class WorkspaceEffectIndex {
  Future<({String sessionId, String toolCallId})?> unresolvedInWorkspace(
    String workspace, {
    required String excluding,
  });
}

/// Adapters can preserve legacy conflict details when both sessions are ordinary.
abstract interface class WorkspaceEffectDisclosure {
  Future<Exception> workspaceConflict(
    String workspace,
    String session,
    String call,
  );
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
  _WorkspaceLease(this.delegate, this.snapshot, this.workspace, this.conflict);
  final Future<Exception> Function(String, String, String) conflict;
  final JournalLease delegate;
  @override
  final JournalData snapshot;
  String? workspace;

  @override
  Future<void> append(int expectedLength, JournalData batch) async {
    final scope = workspace ??= batch.rows
        .map(Transcript.binding)
        .nonNulls
        .firstOrNull;
    if (scope != null &&
        batch.rows.any((e) => e['type'] == 'toolStarted' && isEffect(e))) {
      if (delegate case final WorkspaceEffectLease claims) {
        try {
          await claims.appendClaimed(scope, expectedLength, batch);
        } on UnknownEffect catch (error) {
          throw await conflict(scope, error.session, error.call);
        }
        return;
      }
      throw StateError(
        'Workspace index requires atomic effect claims for writes',
      );
    }
    await delegate.append(expectedLength, batch);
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

/// Trusted host recovery for a manually verified external capability effect.
///
/// Give this operation only to a workspace operator. Authorization must come
/// from the host's identity system, never from the member or model. The
/// callback authorizes the exact verified receipt and must not open the same
/// journal while its writer lease is held. The operation returns no transcript.
typedef AuthorizeEffectReceipt =
    bool Function(
      String workspace,
      String session,
      String call,
      String receipt,
      ExternalEffect effect,
    );

typedef ExternalEffect = ({String id, String revision, SideEffect sideEffect});

final class SessionEffectRecovery {
  SessionEffectRecovery.file(Directory directory, this._authorize)
    : _repository = FileSessionRepository(directory);

  SessionEffectRecovery.stored(
    JournalStore store,
    String session,
    this._authorize,
  ) : _repository = _Repository(store, session);

  final SessionRepository _repository;
  final AuthorizeEffectReceipt _authorize;

  /// Records the operator's receipt without resuming the session or tool.
  /// Repeating the same receipt is idempotent, including concurrent retries.
  Future<void> acknowledge({
    required String workspace,
    required String session,
    required String call,
    required String receipt,
    required ExternalEffect effect,
  }) async {
    if (receipt.isEmpty || receipt.length > 128) {
      throw ArgumentError('Supply an opaque operator receipt ID.');
    }
    if (!_authorize(workspace, session, call, receipt, effect)) {
      throw StateError('Effect receipt is not authorized.');
    }
    SessionJournal? acquired;
    for (var retry = 0; acquired == null; retry++) {
      try {
        acquired = await _repository.open();
      } on SessionBusy {
        if (retry == 20) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
    }
    final writer = acquired;
    try {
      final header = writer.rows.first;
      if (writer.sessionId != session ||
          header['workspace'] != workspace ||
          header['agent'] is! Json ||
          !_authorize(workspace, session, call, receipt, effect)) {
        throw StateError('Effect receipt is not authorized.');
      }
      final state = Transcript.fold(writer.rows);
      final entry = state.calls[call];
      if (entry == null) {
        throw StateError('No matching external effect for this receipt.');
      }
      final duplicate =
          entry['type'] == 'toolReconciled' &&
          entry['operatorReceipt'] == receipt;
      // Earlier operator receipts lacked the capability kind. Accept only
      // an identical receipt for those already reconciled journal rows.
      final capability = duplicate
          ? entry['capability']
          : externalEffectCapability(entry);
      final matches =
          capability is Json &&
          capability['id'] == effect.id &&
          capability['revision'] == effect.revision &&
          entry['sideEffect'] == effect.sideEffect.name;
      final spawn = state.spawnFor(call);
      if (!matches ||
          !duplicate &&
              (!state.unresolved.contains(entry) ||
                  entry['result']?['status'] == 'running' ||
                  spawn != null &&
                      state.jobs[spawn['jobId']]?['type'] == 'jobSpawned')) {
        throw StateError('No matching external effect for this receipt.');
      }
      if (duplicate) return;
      writer.record({
        'type': 'toolReconciled',
        'runId': entry['runId'],
        'toolCallId': call,
        'name': entry['name'],
        'operatorReceipt': receipt,
        'capability': {
          'kind': 'capability',
          'id': effect.id,
          'revision': effect.revision,
        },
        'sideEffect': effect.sideEffect.name,
        'result': {'status': 'unknown', 'reconciliation': 'operatorVerified'},
      });
      if (state.unresolved.length == 1) {
        for (final row in Transcript.fold(writer.rows).recoveryRecords()) {
          writer.record(row);
        }
      }
    } finally {
      await writer.close();
    }
  }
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
    String? handoffParent,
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
        if (handoffParent != null) 'handoffParent': handoffParent,
        if (schedule != null)
          'schedule': {'id': schedule.id, 'occurrence': schedule.occurrence},
      },
    ], const {});
  }

  Future<String> branch(String id, int sequence) async {
    final source = await store.read(_key(id));
    if (source.rows.firstOrNull?['agent'] != null ||
        source.rows.any((row) => row['type'] == 'expertHandoff')) {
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

class _Repository
    implements
        SessionRepository,
        WorkspaceEffectIndex,
        WorkspaceEffectDisclosure {
  @override
  Future<Exception> workspaceConflict(
    String workspace,
    String session,
    String call,
  ) async {
    final own = (await store.read(_key(id))).rows.firstOrNull;
    if (own == null || own['agent'] != null)
      return const WorkspaceEffectConflict();
    final sibling = (await store.read(_key(session))).rows;
    if (sibling.firstOrNull case final header?
        when header['sessionId'] == session && header['agent'] == null) {
      final scope =
          header['workspace'] ??
          sibling.map(Transcript.binding).nonNulls.firstOrNull;
      if (scope == workspace) return UnknownEffect(session, call);
    }
    return const WorkspaceEffectConflict();
  }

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
          guarded
              ? _WorkspaceLease(lease, snapshot, workspace, workspaceConflict)
              : lease,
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
