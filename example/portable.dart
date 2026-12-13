import 'dart:convert';
import 'package:flutter_agent_harness/harness.dart';

/// A single-isolate example. Replace the maps with host transactions.
class ExampleStore implements JournalStore, WorkspaceEffectIndex {
  @override
  Future<({String sessionId, String toolCallId})?> unresolvedInWorkspace(
    String workspace, {
    required String excluding,
  }) async => _conflict(workspace, excluding);

  ({String sessionId, String toolCallId})? _conflict(
    String workspace,
    String excluding,
  ) {
    // One in-memory scan. A persistent host can maintain a transactionally
    // updated workspace index instead of loading each session.
    for (final entry in data.entries) {
      if (entry.key.collection != 'sessions' || entry.key.id == excluding)
        continue;
      final sibling = Transcript.fold(entry.value.rows);
      if (sibling.effectWorkspace != workspace) continue;
      final row = sibling.unresolved.firstOrNull;
      if (row != null)
        return (
          sessionId: entry.key.id,
          toolCallId: row['toolCallId'] as String,
        );
    }
    return null;
  }

  final data = <JournalKey, JournalData>{};
  final owners = <JournalKey, JournalLease>{};
  int reads = 0;
  Future<void> Function(JournalData)? beforeCommit;

  @override
  Future<JournalData> read(JournalKey key) async {
    reads++;
    final value = data[key] ?? const JournalData([]);
    return JournalData(
      (jsonDecode(jsonEncode(value.rows)) as List).cast<Json>(),
      blobs: value.blobs.map((key, value) => MapEntry(key, List.of(value))),
    );
  }

  @override
  Future<JournalLease> acquire(JournalKey key) async {
    if (owners.containsKey(key)) throw SessionBusy();
    final lease = _Lease(this, key);
    owners[key] = lease;
    lease.snapshot = await read(key);
    return lease;
  }
}

class _Lease implements WorkspaceEffectLease {
  _Lease(this.store, this.key);
  final ExampleStore store;
  final JournalKey key;
  @override
  late final JournalData snapshot;

  @override
  Future<void> append(int expectedLength, JournalData batch) =>
      _commit(expectedLength, batch, null);
  @override
  Future<void> appendClaimed(
    String workspace,
    int expectedLength,
    JournalData batch,
  ) => _commit(expectedLength, batch, workspace);

  Future<void> _commit(
    int expectedLength,
    JournalData batch,
    String? workspace,
  ) async {
    await store.beforeCommit?.call(batch);
    // No await between checking the index and publishing the claim.
    if (workspace != null) {
      final conflict = store._conflict(workspace, key.id);
      if (conflict != null)
        throw UnknownEffect(conflict.sessionId, conflict.toolCallId);
    }
    final current = store.data[key] ?? const JournalData([]);
    if (store.owners[key] != this || current.rows.length != expectedLength) {
      throw StateError('Stale writer');
    }
    store.data[key] = JournalData(
      [
        ...current.rows,
        ...(jsonDecode(jsonEncode(batch.rows)) as List).cast<Json>(),
      ],
      blobs: {
        ...current.blobs,
        for (final e in batch.blobs.entries) e.key: List.of(e.value),
      },
    );
  }

  @override
  Future<void> release() async {
    if (store.owners[key] == this) store.owners.remove(key);
  }
}

Future<void> main() async {
  final sessions = Sessions(ExampleStore());
  final id = await sessions.create();
  final session = DurableSession.stored(sessions.session(id));
  final result = await session.submit(
    'one',
    'Check stock',
    (history, _) async => history.last['role'] == 'tool'
        ? Reply.answer('Stock: ${history.last["result"]["count"]}')
        : Reply.call('inventory', {}),
    (_) async => false,
    tools: {
      'inventory': Tool((_) => {'count': 3}),
    },
  );
  await session.close();
  final reopened = DurableSession.stored(sessions.session(id));
  print('${result.answer} (${(await reopened.read()).events.length} events)');
  await reopened.close();
}

class ExampleDocuments
    implements GuardedDocumentStore, CoordinatedDocumentStore {
  @override
  Future<T> transactWithAuthority<T>(
    JournalKey key,
    DocumentStore authority,
    JournalKey guard,
    ({T result, Json? replacement}) Function(Json?, Json?) change,
  ) {
    if (authority is! ExampleDocuments) {
      throw ToolFailure('atomicMemoryAuthorizationRequired');
    }
    // Both maps belong to this isolate. The read, check and replacement
    // execute synchronously inside the memory transaction.
    return transact<T>(
      key,
      (current) => change(
        current,
        jsonDecode(authority.values[guard] ?? 'null') as Json?,
      ),
    );
  }

  @override
  Future<T> transactGuarded<T>(
    JournalKey key,
    JournalKey guard,
    ({T result, Json? replacement}) Function(Json?, Json?) change,
  ) => transact<T>(
    key,
    (current) => change(current, jsonDecode(values[guard] ?? 'null') as Json?),
  );

  final values = <JournalKey, String>{};
  @override
  Future<T> transact<T>(
    JournalKey key,
    ({T result, Json? replacement}) Function(Json? current) change,
  ) async {
    // No suspension between the read and replacement in this isolate.
    final update = change(jsonDecode(values[key] ?? 'null') as Json?);
    if (update.replacement != null)
      values[key] = jsonEncode(update.replacement);
    return update.result;
  }
}
