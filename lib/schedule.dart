import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'adapters/storage.dart';
import 'runtime.dart' show Json, newId;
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
  }) : _directory = privateDirectory(directory),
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
        final rows = <String, Json>{};
        var recovered = false;
        for (final row in (saved['schedules'] as List).cast<Json>()) {
          final interrupted = row['lastStatus'] == 'running';
          rows[row['id'] as String] = interrupted
              ? {
                  ...row,
                  'lastStatus': 'interrupted',
                  'lastSessionId':
                      row['lastSessionId'] ??
                      recoverSession?.call(
                        row['id'] as String,
                        row['runs'] as int,
                      ),
                }
              : row;
          recovered |= interrupted;
        }
        if (recovered) {
          _save(rows);
        } else {
          _rows = rows;
        }
      }
      _arm();
    } catch (_) {
      closeGraphLock(_lock!);
      rethrow;
    }
  }

  final Directory _directory;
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

  List<Json> list() => _rows.values.map(_public).toList();

  Json add({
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
    _arm();
    return _public(row);
  }

  Json pause(String id) {
    _requireOpen();
    final row = _rows[id];
    if (row == null) throw const FormatException('Unknown schedule');
    final paused = {...row, 'paused': true, 'nextFireAt': null};
    _save({..._rows, id: paused});
    _arm();
    return _public(paused);
  }

  bool delete(String id) {
    _requireOpen();
    if (!_rows.containsKey(id)) return false;
    _save({..._rows}..remove(id));
    _arm();
    return true;
  }

  Json _public(Json row) => {...row}..remove('job');

  void _save(Map<String, Json> rows) {
    writeExternalJson(_file, {
      'schemaVersion': 1,
      'schedules': rows.values.toList(),
    });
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
    if (_lock == null) return;
    DateTime? first;
    for (final row in _rows.values) {
      if (_running.containsKey(row['id'])) continue;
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
        if (_running.containsKey(id) || _due(row)?.isAfter(now) != false) {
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
        _running[id] = Future.microtask(
          () => _execute(id, {
            ...row['job'] as Json,
            'scheduleId': id,
            'occurrence': count,
          }),
        );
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
      int? code;
      String? sessionId;
      try {
        code = await _run(job, (startedSessionId) {
          final current = _rows[id];
          if (_lock == null ||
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
    while (_lock != null && _rows[id] != null) {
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
    if (_lock == null) throw StateError('Schedule store is closed');
  }

  /// Cancels future fires and drains callbacks. The host owns interruption of
  /// any work its callback has already started.
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    final lock = _lock!;
    _lock = null;
    _timer?.cancel();
    _timer = null;
    _wakeResultWriters();
    try {
      await Future.wait(_running.values.toList());
    } finally {
      closeGraphLock(lock);
    }
  }
}
