import 'dart:async';
import 'dart:convert';
import 'dart:collection';

import 'runtime.dart';

/// Opaque business identifiers. Values are never interpreted as paths.
typedef JournalKey = ({String collection, String id});

/// A consistent snapshot or atomic append, including associated binary data.
/// Adapters must detach values from their backing store.
class JournalData {
  const JournalData(this.rows, {this.blobs = const {}});
  final List<Json> rows;
  final Map<String, List<int>> blobs;
}

/// Exclusive ownership from snapshot acquisition through release. Each append
/// commits independently (never wrap the whole tool loop in a transaction).
abstract interface class JournalLease {
  JournalData get snapshot;

  /// expectedLength counts all rows across all streams, not a worker's
  /// sequence. A blob-only append with zero rows is valid and atomic.
  Future<void> append(int expectedLength, JournalData batch);
  Future<void> release();
}

abstract interface class JournalStore {
  /// Empty snapshot for a missing journal.
  Future<JournalData> read(JournalKey key);

  /// Acquire or throw SessionBusy. Fence stale owners on every commit.
  Future<JournalLease> acquire(JournalKey key);
}

class SessionBusy implements Exception {
  @override
  String toString() => 'Session busy';
}

/// One writer, including synchronous callbacks from streaming models and jobs.
/// Concurrent flushes join the same drain. A failed commit poisons this writer.
class JournalBuffer {
  static Future<JournalBuffer> acquire(
    JournalStore store,
    JournalKey key,
  ) async {
    final lease = await store.acquire(key);
    try {
      return JournalBuffer(lease);
    } catch (_) {
      await lease.release();
      rethrow;
    }
  }

  JournalBuffer(JournalLease lease) : this._(lease, lease.snapshot);
  JournalBuffer._(this.lease, JournalData snapshot)
    : rows = [...snapshot.rows],
      blobs = {...snapshot.blobs},
      _committed = snapshot.rows.length;
  final JournalLease lease;
  final List<Json> rows;
  final Map<String, List<int>> blobs;
  final _pending = <String, List<int>>{};
  int _committed;
  final _notifications = Queue<(int, void Function())>();
  void afterCommit(void Function() notify) {
    if (_committed == rows.length) {
      notify();
    } else {
      _notifications.add((rows.length, notify));
    }
  }

  Future<void>? _draining, _closing;

  void add(Json row) {
    if (_closing != null) throw StateError('Closed journal');
    rows.add(jsonDecode(jsonEncode(row)) as Json);
  }

  void put(String key, List<int> data) {
    if (_closing != null) throw StateError('Closed journal');
    blobs[key] = _pending[key] = List.unmodifiable(data);
  }

  Future<void> flush() => _draining ??= _drain();

  Future<void> _drain() async {
    // Defer even an empty drain so _draining is assigned before it is cleared.
    await Future<void>.value();
    while (_committed != rows.length || _pending.isNotEmpty) {
      final batch = JournalData(
        rows.sublist(_committed),
        blobs: Map.of(_pending),
      );
      _pending.clear();
      await lease.append(_committed, batch);
      _committed += batch.rows.length;
      while (_notifications.isNotEmpty &&
          _notifications.first.$1 <= _committed) {
        _notifications.removeFirst().$2();
      }
    }
    _draining = null;
  }

  Future<void> close() => _closing ??= _close();
  Future<void> _close() async {
    try {
      await flush();
    } finally {
      await lease.release();
    }
  }
}

/// Replace a document atomically under a per-key lock or version check.
/// The synchronous callback receives an isolated copy and runs only after
/// acquiring ownership. Keep that ownership until the callback returns.
/// Null replacement means no write. Exceptions abort. For rule reads paired
/// with file memory, the callback performs the synchronous file transaction.
/// Invoke it once with current rules, never speculatively on a stale snapshot.
abstract interface class DocumentStore {
  Future<T> transact<T>(
    JournalKey key,
    ({T result, Json? replacement}) Function(Json? current) change,
  );
}

/// Read the guard and update the target in a single serializable transaction.
/// Both keys must remain stable until commit, including absent documents.
/// Used when memory and its rules share this adapter.
abstract interface class GuardedDocumentStore implements DocumentStore {
  Future<T> transactGuarded<T>(
    JournalKey key,
    JournalKey guard,
    ({T result, Json? replacement}) Function(Json? current, Json? guard) change,
  );
}

/// Optional on the memory adapter when rules use a separate adapter.
/// Acquire the memory key first. Read [guard] from [authority] under a
/// shared transaction or read lease that prevents changes until commit.
/// Reject unsupported authorities before running the callback. A cached
/// snapshot or an independent read before acquiring the key is insufficient.
abstract interface class CoordinatedDocumentStore implements DocumentStore {
  Future<T> transactWithAuthority<T>(
    JournalKey key,
    DocumentStore authority,
    JournalKey guard,
    ({T result, Json? replacement}) Function(Json? current, Json? guard) change,
  );
}
