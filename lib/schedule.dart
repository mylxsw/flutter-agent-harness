import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'adapters/storage.dart';
import 'runtime.dart' show Json, newId, HostFailure;
import 'storage.dart';
import 'src/graph_files.dart';

typedef _ScheduleRunner =
    Future<int> Function(Json job, void Function(String) sessionStarted);

/// Owns one store of recurring schedules. A fire is claimed durably before
/// calling the host. Missed occurrences coalesce and a claimed fire is never
/// replayed after a restart.
final class ScheduleManager {
  ScheduleManager(
    Directory directory, {
    required _ScheduleRunner run,
    String? Function(String id, int occurrence)? recoverSession,
    required void Function(Object, StackTrace) onError,
  }) : _files = privateDirectory(directory),
       _journal = null,
       _run = run,
       _onError = onError {
    _lock = lockGraphDirectory(_directory.path);
    if (_lock == null) throw UnsupportedError('Schedules require POSIX');
    try {
      final saved = readExternalJson(_file);
      if (saved != null) {
        if (saved['schemaVersion'] != 1) {
          throw const FormatException('Unsupported schedule store');
        }
        _restore((saved['schedules'] as List).cast<Json>(), recoverSession);
      }
      _arm();
    } catch (_) {
      closeGraphLock(_lock!);
      rethrow;
    }
  }

  ScheduleManager._stored(this._journal, this._run, this._onError)
    : _files = null;

  /// Each claim commits before the callback. A committed claim left running
  /// on restart becomes interrupted and is never executed a second time.
  static Future<ScheduleManager> open(
    JournalStore store, {
    required String namespace,
    required _ScheduleRunner run,
    FutureOr<String?> Function(String id, int occurrence)? recoverSession,
    required void Function(Object, StackTrace) onError,
  }) async {
    final journal = await JournalBuffer.acquire(store, (
      collection: 'schedules',
      id: namespace,
    ));
    try {
      final manager = ScheduleManager._stored(journal, run, onError);
      final latest = <String, Json>{};
      for (final entry in journal.rows) {
        final id = entry['id'] as String;
        if (entry['schemaVersion'] != 1 ||
            entry['deleted'] != true && entry['record']?['id'] != id)
          throw const FormatException('Invalid schedule record');
        if (entry['deleted'] == true) {
          latest.remove(id);
        } else {
          latest[id] = entry['record'];
        }
      }
      manager._rows = latest;
      final sessions = <String, String?>{};
      if (recoverSession != null) {
        for (final entry in latest.entries) {
          final row = entry.value;
          if (row['lastStatus'] == 'running' && row['lastSessionId'] == null) {
            sessions[entry.key] = await recoverSession(
              entry.key,
              row['runs'] as int,
            );
          }
        }
      }
      manager._restore(latest.values, (id, _) => sessions[id]);
      await manager._flush();
      manager._arm();
      return manager;
    } catch (error, stack) {
      try {
        await journal.close();
      } finally {
        Error.throwWithStackTrace(error, stack);
      }
    }
  }

  void _restore(
    Iterable<Json> saved,
    String? Function(String, int)? recoverSession,
  ) {
    final rows = <String, Json>{};
    var recovered = false;
    for (final row in saved) {
      final interrupted = row['lastStatus'] == 'running';
      rows[row['id'] as String] = interrupted
          ? {
              ...row,
              'lastStatus': 'interrupted',
              'lastSessionId':
                  row['lastSessionId'] ??
                  recoverSession?.call(row['id'] as String, row['runs'] as int),
            }
          : row;
      recovered |= interrupted;
    }
    if (recovered) {
      _save(rows);
    } else {
      _published = _rows = rows;
    }
  }

  final Directory? _files;
  Directory get _directory => _files!;
  final JournalBuffer? _journal;
  bool _closed = false, _failed = false;
  bool get _open => !_closed && !_failed;
  Map<String, Json> _published = {};
  // A later mutation can join the same drain. Only wait for the rows of
  // this operation, so a failed later claim cannot undo a successful add.
  Future<void> _flush() {
    if (_journal == null) return Future.value();
    final committed = Completer<void>();
    _journal.afterCommit(committed.complete);
    unawaited(
      _journal.flush().catchError((Object error, StackTrace stack) {
        _failed = true;
        _timer?.cancel();
        if (!committed.isCompleted) {
          committed.completeError(HostFailure('schedules', error), stack);
        }
      }),
    );
    return committed.future;
  }

  final _ScheduleRunner _run;
  final void Function(Object, StackTrace) _onError;
  File get _file => File(p.join(_directory.path, 'index.json'));
  int? _lock;
  Map<String, Json> _rows = {};
  final _running = <String, Future<void>>{};
  Timer? _timer, _resultRetry;
  Completer<void>? _resultReady;
  Future<void>? _closing;

  bool get hasPendingWork => _running.isNotEmpty || _timer?.isActive == true;

  List<Json> list() => _published.values.map(_public).toList();

  Future<Json> addAsync({
    required String prompt,
    required String workspace,
    required int everySeconds,
    required int maxRuns,
    String? config,
    String? model,
    String? profile,
  }) async {
    final result = _add(
      prompt: prompt,
      workspace: workspace,
      everySeconds: everySeconds,
      maxRuns: maxRuns,
      config: config,
      model: model,
      profile: profile,
    );
    await _flush();
    _arm();
    return result;
  }

  Json add({
    required String prompt,
    required String workspace,
    required int everySeconds,
    required int maxRuns,
    String? config,
    String? model,
    String? profile,
  }) {
    if (_journal != null) throw StateError('Use addAsync for stored schedules');
    return _add(
      prompt: prompt,
      workspace: workspace,
      everySeconds: everySeconds,
      maxRuns: maxRuns,
      config: config,
      model: model,
      profile: profile,
    );
  }

  Json _add({
    required String prompt,
    required String workspace,
    required int everySeconds,
    required int maxRuns,
    String? config,
    String? model,
    String? profile,
  }) {
    _requireOpen();
    if (everySeconds < 1 ||
        everySeconds > 31536000 ||
        maxRuns < 1 ||
        prompt.trim().isEmpty ||
        workspace.isEmpty ||
        model != null && profile != null) {
      throw const FormatException('Invalid schedule');
    }
    final id = newId();
    final row = <String, dynamic>{
      'id': id,
      'workspace': workspace,
      'everySeconds': everySeconds,
      'maxRuns': maxRuns,
      'runs': 0,
      'paused': false,
      'nextFireAt': _next(everySeconds),
      'job': {
        'prompt': prompt,
        'workspace': workspace,
        'config': ?config,
        'model': ?model,
        'profile': ?profile,
      },
    };
    _save({..._rows, id: row});
    if (_journal == null) _arm();
    return _public(row);
  }

  Future<Json> pauseAsync(String id) async {
    final result = _pause(id);
    await _flush();
    return result;
  }

  Json pause(String id) {
    if (_journal != null)
      throw StateError('Use pauseAsync for stored schedules');
    return _pause(id);
  }

  Json _pause(String id) {
    _requireOpen();
    final row = _rows[id];
    if (row == null) throw const FormatException('Unknown schedule');
    final paused = {...row, 'paused': true, 'nextFireAt': null};
    _save({..._rows, id: paused});
    _arm();
    return _public(paused);
  }

  Future<bool> deleteAsync(String id) async {
    final result = _delete(id);
    await _flush();
    return result;
  }

  bool delete(String id) {
    if (_journal != null)
      throw StateError('Use deleteAsync for stored schedules');
    return _delete(id);
  }

  bool _delete(String id) {
    _requireOpen();
    if (!_rows.containsKey(id)) return false;
    _save({..._rows}..remove(id));
    _arm();
    return true;
  }

  Json _public(Json row) => {...row}..remove('job');

  void _save(Map<String, Json> rows) {
    if (_journal == null) {
      writeExternalJson(_file, {
        'schemaVersion': 1,
        'schedules': rows.values.toList(),
      });
      _published = rows;
    } else {
      for (final entry in rows.entries) {
        if (!identical(_rows[entry.key], entry.value)) {
          _journal.add({
            'schemaVersion': 1,
            'id': entry.key,
            'record': entry.value,
          });
        }
      }
      for (final id in _rows.keys.where((id) => !rows.containsKey(id))) {
        _journal.add({'schemaVersion': 1, 'id': id, 'deleted': true});
      }
      _journal.afterCommit(() => _published = rows);
    }
    _rows = rows;
  }

  DateTime? _due(Json row) => switch (row['nextFireAt']) {
    final String value => DateTime.parse(value),
    _ => null,
  };

  String _next(int seconds) =>
      DateTime.now().toUtc().add(Duration(seconds: seconds)).toIso8601String();

  void _arm({Duration minimum = Duration.zero}) {
    _timer?.cancel();
    _timer = null;
    if (!_open) return;
    DateTime? first;
    for (final row in _rows.values) {
      if (!_published.containsKey(row['id']) || _running.containsKey(row['id']))
        continue;
      final due = _due(row);
      if (due != null && (first == null || due.isBefore(first))) first = due;
    }
    if (first == null) return;
    final delay = first.difference(DateTime.now());
    _timer = Timer(delay < minimum ? minimum : delay, _fire);
  }

  void _fire() {
    final now = DateTime.now();
    var minimum = Duration.zero;
    try {
      for (final row in _rows.values.toList()) {
        final id = row['id'] as String;
        if (!_published.containsKey(id) ||
            _running.containsKey(id) ||
            _due(row)?.isAfter(now) != false) {
          continue;
        }
        final count = (row['runs'] as int) + 1;
        _save({
          ..._rows,
          id: {
            ...row,
            'runs': count,
            'nextFireAt': count < (row['maxRuns'] as int)
                ? _next(row['everySeconds'] as int)
                : null,
            'lastFireAt': now.toUtc().toIso8601String(),
            'lastStatus': 'running',
            'lastExitCode': null,
            'lastSessionId': null,
          },
        });
        final job = <String, dynamic>{
          ...row['job'] as Json,
          'scheduleId': id,
          'occurrence': count,
        };
        _running[id] = _journal == null
            ? Future.microtask(() => _execute(id, job))
            : _execute(id, job);
      }
    } catch (error, stack) {
      minimum = const Duration(seconds: 1);
      _onError(error, stack);
    } finally {
      _arm(minimum: minimum);
    }
  }

  Future<void> _execute(String id, Json job) async {
    try {
      // The claim owns this occurrence. Later pause/delete operations
      // only control future claims, never this callback or its job snapshot.
      if (_journal != null) await _flush();
      int? code;
      String? sessionId;
      try {
        code = await _run(job, (startedSessionId) {
          final current = _rows[id];
          if (!_open ||
              current == null ||
              current['runs'] != job['occurrence'] ||
              current['lastStatus'] != 'running') {
            return;
          }
          sessionId = startedSessionId;
          try {
            _save({
              ..._rows,
              id: {...current, 'lastSessionId': sessionId},
            });
            if (_journal != null) unawaited(_flush().catchError(_onError));
          } on FileSystemException catch (error, stack) {
            // The journal already identifies this run. Retry the projection
            // with the exit result, or reconcile it from that journal on open.
            _onError(error, stack);
          }
        });
      } catch (error, stack) {
        _onError(error, stack);
      }
      await _publishResult(id, code, sessionId);
    } catch (error, stack) {
      _onError(error, stack);
    } finally {
      _running.remove(id);
      _arm();
    }
  }

  Future<void> _publishResult(String id, int? code, String? sessionId) async {
    var reported = false;
    while (_open && _rows[id] != null) {
      final current = _rows[id]!;
      try {
        _save({
          ..._rows,
          id: {
            ...current,
            'lastStatus': code == 0 ? 'succeeded' : 'failed',
            'lastExitCode': code,
            'lastSessionId': sessionId ?? current['lastSessionId'],
          },
        });
        if (_journal != null) await _flush();
        return;
      } on FileSystemException catch (error, stack) {
        if (!reported) _onError(error, stack);
        reported = true;
        await _waitForResultRetry();
      }
    }
  }

  Future<void> _waitForResultRetry() {
    if (_resultReady case final pending?) return pending.future;
    final retry = _resultReady = Completer<void>();
    _resultRetry = Timer(const Duration(seconds: 1), _wakeResultWriters);
    return retry.future;
  }

  void _wakeResultWriters() {
    _resultRetry?.cancel();
    _resultRetry = null;
    final pending = _resultReady;
    _resultReady = null;
    pending?.complete();
  }

  void _requireOpen() {
    if (!_open) throw StateError('Schedule store is closed');
  }

  /// Cancels future fires and drains callbacks. The host owns interruption of
  /// any work its callback has already started.
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    final lock = _lock;
    _closed = true;
    _lock = null;
    _timer?.cancel();
    _timer = null;
    _wakeResultWriters();
    try {
      await Future.wait(_running.values.toList());
    } finally {
      if (lock != null) closeGraphLock(lock);
      try {
        await _journal?.close();
      } catch (error) {
        throw HostFailure('schedules', error);
      }
    }
  }
}
