part of '../runtime.dart';

/// A detached, immutable view. IDs are local to this session and run.
/// Arguments are evidence, never an authorization to execute a call.
typedef ToolCallView = ({
  String toolCallId,
  String name,
  Json arguments,
  bool argumentsRedacted,
});

typedef ToolCallBatch = ({
  String sessionId,
  String runId,
  List<ToolCallView> previous,
  List<ToolCallView> calls,
});

/// Return current local call IDs mapped to earlier local IDs whose success
/// the host requires. Called once per new tool response, never on replay.
typedef BindToolDependencies =
    Map<String, List<String>> Function(ToolCallBatch batch);

/// Keep the ledger separate from model history, which can be compacted,
/// contain other runs, and omit unfinished calls.
final class _ToolDependencies {
  _ToolDependencies(this.sessionId, this.runId, Iterable<Json> events) {
    List<Json> batch = const [];
    for (final row in events) {
      if (row['sessionId'] != sessionId || row['runId'] != runId) continue;
      switch (row['type']) {
        case 'modelResponded' when row['purpose'] != 'compaction':
          // A new response ends revision even if the host stopped binding.
          _revised.clear();
          batch = const [];
          if (row['successDependencies'] case final Json declarations) {
            batch = (row['calls'] as List).cast<Json>();
            _register(batch, declarations);
          }
        case 'approvalRequested' when tracks(row['toolCallId']):
          approvals[row['toolCallId']] = row;
        case 'approvalDecided'
            when row['approved'] == false && row['reviseBatch'] == true:
          final index = batch.indexWhere(
            (call) => call['toolCallId'] == row['toolCallId'],
          );
          if (index >= 0) {
            for (final call in batch.skip(index + 1)) {
              _revised.add(call['toolCallId']);
            }
          }
        case 'toolFinished' || 'toolReconciled':
          record(row);
      }
    }
  }

  final String sessionId, runId;
  final _calls = <String, ToolCallView>{};
  final _required = <String, List<String>?>{};
  final _blocks = <String, ({String reason, String? source})?>{};
  final approvals = <String, Json>{};
  final _selective = <String>{};
  final _revised = <String>{};

  bool revises(String id) => _revised.contains(id);

  bool selective(String id) => _selective.contains(id);

  bool tracks(String id) => _calls.containsKey(id);

  ToolCallView _view(Json call) => (
    toolCallId: call['toolCallId'],
    name: call['name'],
    arguments: _freeze(call['arguments']) as Json,
    argumentsRedacted: call['argumentsRedacted'] == true,
  );

  Json bind(List<Json> calls, BindToolDependencies binder) {
    final declarations = binder((
      sessionId: sessionId,
      runId: runId,
      previous: List.unmodifiable(_calls.values),
      calls: List.unmodifiable(calls.map(_view)),
    ));
    return _register(calls, declarations);
  }

  // Validate in dispatch order on admission and replay. Null is a durable
  // invalid reference; never store an untrusted ID or an unknown target.
  Json _register(List<Json> calls, Json declarations) {
    final accepted = <String, dynamic>{};
    for (final call in calls) {
      final view = _view(call);
      final id = view.toolCallId;
      if (_calls.containsKey(id))
        throw const FormatException('Duplicate local tool call');
      if (declarations.containsKey(id)) {
        final refs = declarations[id];
        final valid = refs is List && refs.every(_calls.containsKey);
        final ids = valid ? refs.cast<String>().toSet().toList() : null;
        accepted[id] = _required[id] = ids;
      }
      _calls[id] = view;
    }
    if (accepted.values.any((refs) => refs == null || refs.isNotEmpty)) {
      _selective.addAll(calls.map((call) => call['toolCallId'] as String));
    }
    return accepted;
  }

  void record(Json row) {
    final id = row['toolCallId'];
    if (id is! String || !tracks(id)) return;
    final result = row['result'] as Json;
    // Derive transitive causes from validated edges, never from an ID or
    // reason supplied by a tool in its result.
    if (result['status'] == 'skipped') {
      if (_block(id) case final cause?) {
        _blocks[id] = cause;
        return;
      }
    }
    final reason = switch (result['status']) {
      'ok' when (!result.containsKey('exitCode') || result['exitCode'] == 0) =>
        null,
      'denied' => 'dependencyDenied',
      'pending' || 'running' || 'paused' || 'notStarted' => 'dependencyPending',
      'interrupted' || 'unknown' => 'dependencyUnknown',
      _ => 'dependencyFailed',
    };
    _blocks[id] = reason == null ? null : (reason: reason, source: id);
  }

  ({String reason, String? source})? _block(String id) {
    if (!_required.containsKey(id)) return null;
    final refs = _required[id];
    if (refs == null) return (reason: 'invalidDependency', source: null);
    for (final source in refs) {
      if (!_blocks.containsKey(source))
        return (reason: 'dependencyPending', source: source);
      if (_blocks[source] case final cause?) return cause;
    }
    return null;
  }

  Json? skip(String id) {
    final cause = _block(id);
    if (cause == null) return null;
    return {
      'status': 'skipped',
      'reason': cause.reason,
      'toolCallId': id,
      if (cause.source != null) 'dependencyToolCallId': cause.source,
    };
  }
}
