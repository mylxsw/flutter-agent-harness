import 'dart:convert';
import 'package:path/path.dart' as p;
import 'runtime.dart';
import 'command.dart' show isCommandTool;
import 'workspace.dart' show observationPath;
import 'inputs.dart' show renderInput;

// Historical journals predate the provenance marker. Require confirmation
// for ambiguous names instead of treating an old local write as virtual.
bool requiresLocalFiles(Json event) =>
    event['localFile'] != false && fileToolNames.contains(event['name']);

bool isWrite(Json event) =>
    ['write_file', 'edit_file', 'delete_file'].contains(event['name']);

bool isEffect(Json event) =>
    isWrite(event) || ['exec', 'write'].contains(event['sideEffect']);

/// The persisted capability and effect class of an externally executed action.
Json? externalEffectCapability(Json event) {
  final capability = event['capability'];
  if (capability is! Json ||
      capability['kind'] != 'capability' ||
      capability['id'] is! String ||
      capability['revision'] is! String ||
      !isEffect(event) ||
      requiresLocalFiles(event) ||
      isCommandTool(event['name'])) {
    return null;
  }
  return capability;
}

/// A completed turn may have retried a rejected directory listing or search.
/// Keep effect, access and availability failures visible to shell callers.
int completedToolExitCode(Iterable<Json> events) {
  final pending = <(String, String, String?)>{};
  var failure = 0;
  for (final event in events.where((e) => e['type'] == 'toolFinished')) {
    final name = event['name'];
    final args = event['arguments'];
    final result = event['result'];
    final status = result?['status'];
    if ((name == 'list_dir' || name == 'search_text') &&
        args is Json &&
        (args['path'] == null || args['path'] is String) &&
        (name == 'list_dir' || args['query'] is String)) {
      final target = (
        name as String,
        observationPath(args),
        name == 'search_text' ? args['query'] as String : null,
      );
      final reason = result?['reason'];
      // Older journals can describe an empty root as a path resolution error.
      final emptyRoot =
          args['path'] == '' &&
          (reason == 'outsideWorkspace' ||
              reason ==
                  'Invalid argument(s): Expected a workspace-relative path');
      if (status == 'rejected' &&
          (emptyRoot ||
              const {
                'invalidCursor',
                'invalidLimit',
                'invalidArguments',
              }.contains(reason))) {
        pending.add(target);
        continue;
      }
      if (status == 'ok' ||
          (status == null &&
              result?[name == 'list_dir' ? 'entries' : 'matches'] is List)) {
        pending.remove(target);
      }
    }
    if (failure == 0) {
      failure = switch (status) {
        'denied' => 2,
        'conflict' => 4,
        'unavailable' || 'rejected' => 1,
        _ => 0,
      };
    }
  }
  if (failure != 0) return failure;
  return pending.isEmpty ? 0 : 1;
}

String externalResumeRequest(Json pause) =>
    'external-${pause['runId']}-${pause['sequence']}';

class GrantRecoveryRequired implements Exception {
  const GrantRecoveryRequired({this.unboundOperation});
  final String? unboundOperation;
  @override
  String toString() => unboundOperation == null
      ? 'Supply the original workspace rule store to recover this approval'
      : 'Unbound workspace approval. Review and revoke the old rule before '
            'calling rejectLegacyGrant for $unboundOperation';
}

/// A turn in conversation order. An active deletion keeps the question
/// visible and exposes the operation ID the host can use to restore the reply.
typedef TranscriptTurn = ({
  String runId,
  String userMessage,
  List<Json> images,
  int userSequence,
  String? answer,
  int? answerSequence,
  String? adapter,
  String? model,
  String? responseModel,
  int version,
  String? deleteOperationId,
});

bool isReplyEdit(Json row) => const {
  'replyRegenerated',
  'replyDeleted',
  'replyRestored',
}.contains(row['type']);

class Transcript {
  final jobs = <String, Json>{};
  final List<Json> events;
  final starts = <String, Json>{},
      finishes = <String, Json>{},
      calls = <String, Json>{};
  final requests = <String, Json>{};
  final _replacements = <String, Json>{};
  final _deletions = <String, Json>{};
  final _versions = <String, int>{};
  final _answerModels = <String, Json>{};
  int _lastEditIndex = -1;

  /// Pass this snapshot's sequence to a durable edit.
  int get sequence => events.lastOrNull?['sequence'] as int? ?? 0;

  Iterable<TranscriptTurn> get visibleTurns sync* {
    for (final entry in starts.entries) {
      final id = entry.key, start = entry.value;
      final finish = finishes[id], edit = _replacements[id];
      final deleted = _deletions[id];
      final answer = deleted == null
          ? ((edit ?? finish)?['answer'] as String?)
          : null;
      final metadata = answer == null ? null : edit ?? _answerModels[id];
      final model = metadata?['model'];
      final userSequence = start['sequence'] as int;
      final finishSequence = finish?['sequence'] as int?;
      // A branch's synthetic finish follows the message that was selected.
      final answerSequence =
          finishSequence != null && finish?['status'] == 'branched'
          ? finishSequence - 1
          : finishSequence;
      yield (
        runId: id,
        userMessage: start['message'] as String,
        images: List.unmodifiable(
          (start['images'] as List? ?? []).cast<Json>(),
        ),
        userSequence: userSequence,
        answer: answer,
        answerSequence: answer == null ? null : _versions[id] ?? answerSequence,
        adapter: metadata?['provider']?['adapter'] as String?,
        model: (model is Json ? model['model'] : model) as String?,
        responseModel: metadata?['responseModel'] as String?,
        version: _versions[id] ?? finishSequence ?? userSequence,
        deleteOperationId: deleted?['operationId'] as String?,
      );
    }
  }

  // Standalone planners and tools also accept rows without session metadata.
  static Iterable<Json> projectEvents(List<Json> rows) =>
      rows.any(isReplyEdit) ? Transcript.fold(rows).effectiveEvents : rows;

  /// Conversation evidence for context planning and history_search. The raw
  /// events, call states and request receipts remain available for recovery.
  Iterable<Json> get effectiveEvents sync* {
    for (final (index, row) in events.indexed) {
      final id = row['runId'];
      switch (row['type']) {
        case 'runFinished':
          if (_deletions.containsKey(id)) {
            yield {...row}..remove('answer');
            continue;
          }
          if (_replacements[id] case final replacement?) {
            yield {...row, 'answer': replacement['answer']};
            continue;
          }
        case 'modelResponded':
          if (_deletions.containsKey(id) ||
              _replacements.containsKey(id) && row['kind'] == 'answer') {
            continue;
          }
        case 'toolProposed' || 'toolFinished' || 'toolReconciled':
          if (_deletions.containsKey(id)) continue;
          // Cached search results may contain verbatim excerpts or ranges
          // from a reply or summary that was visible before the edit.
          if (row['type'] != 'toolProposed' &&
              row['name'] == 'history_search' &&
              index < _lastEditIndex) {
            yield {
              ...row,
              'result': {'status': 'historyChanged'},
            };
            continue;
          }
        case 'compactionCommitted':
          if (index < _lastEditIndex) continue;
        case 'replyRegenerated':
          if (_deletions.containsKey(id) ||
              !identical(_replacements[id], row)) {
            continue;
          }
      }
      yield row;
    }
  }

  String? workspace;
  String? _fileRoot;
  String? get fileRoot => _fileRoot;
  String? get effectWorkspace => workspace ?? fileRoot;

  static Map<String, Json> pendingGrants(Iterable<Json> events) {
    final pending = <String, Json>{};
    for (final row in events) {
      if (row['operationId'] case final String id) {
        if (row['type'] == 'workspaceGrantRequested') pending[id] = row;
        if (row['type'] == 'approvalDecided' ||
            row['type'] == 'workspaceGrantAborted')
          pending.remove(id);
      }
    }
    return pending;
  }

  // Effect claims use the physical root when no logical ID was supplied.
  // Existing grants must keep their original rule partition independently.
  String policyWorkspace({String? suppliedRoot, Json? grant}) {
    if (workspace case final id?) return id;
    final sessionId = events.first['sessionId'] as String;
    final root = fileRoot ?? suppliedRoot;
    // A claim in a mixed-version history belongs to the policy that
    // evaluated that invocation, not an unrelated earlier or later call.
    String? scopeOf(Object? value) {
      if (value == null) return null;
      if (value is String && (value == sessionId || value == root))
        return value;
      throw const GrantRecoveryRequired();
    }

    final recorded = scopeOf(grant?['grantWorkspace']);
    for (final row in events.reversed) {
      // A branch inherits audit history, never the parent's session rules.
      if (row['type'] == 'sessionBranched')
        return recorded ?? root ?? sessionId;
      if (grant == null &&
          const {
            'approvalDecided',
            'workspaceGrantAborted',
          }.contains(row['type']) &&
          row['operationId'] != null) {
        if (scopeOf(row['grantWorkspace']) case final scope?) return scope;
        // Older terminal receipts omitted the verified scope. Resolve the
        // matching intent within this branch, never an adjacent tool's policy.
        final intents = events.reversed
            .skipWhile((e) => !identical(e, row))
            .skip(1)
            .takeWhile((e) => e['type'] != 'sessionBranched')
            .where(
              (e) =>
                  e['type'] == 'workspaceGrantRequested' &&
                  e['operationId'] == row['operationId'],
            )
            .toList();
        if (intents.length != 1 ||
            intents.single['runId'] != row['runId'] ||
            intents.single['toolCallId'] != row['toolCallId'])
          throw const GrantRecoveryRequired();
        return policyWorkspace(
          suppliedRoot: suppliedRoot,
          grant: intents.single,
        );
      }
      if (row['type'] != 'policyEvaluated') continue;
      if (grant == null &&
          row['workspace'] != sessionId &&
          row['workspace'] != root)
        continue;
      if (grant != null &&
          (row['toolCallId'] != grant['toolCallId'] ||
              row['runId'] != grant['runId'] ||
              row['sequence'] >= grant['sequence']))
        continue;
      if (scopeOf(row['workspace']) case final scope?) {
        if (recorded != null && recorded != scope)
          throw const GrantRecoveryRequired();
        return scope;
      }
    }
    if (recorded != null) return recorded;
    if (grant != null &&
        root != null &&
        events.any(
          (e) => e['type'] == 'policyEvaluated' && e['workspace'] != null,
        ))
      throw const GrantRecoveryRequired();
    // Intermediate builds recorded workspaceBound separately before the
    // first run, but used the session ID to select the rule store.
    if (events.any(
      (e) => e['type'] == 'workspaceBound' && e['legacy'] != true,
    )) {
      return sessionId;
    }
    return root ?? sessionId;
  }

  static String? binding(Json row) => switch (row['type']) {
    'sessionCreated'
        when row['workspace'] is String && p.isAbsolute(row['workspace']) =>
      row['workspace'],
    'workspaceBound' ||
    'runStarted' ||
    'runResumed' => row['fileRoot'] as String?,
    _ => null,
  };
  Transcript.fold(Iterable<Json> rows) : events = rows.toList() {
    for (final (index, e) in events.indexed) {
      if (binding(e) case final root?) {
        if (!p.isAbsolute(root) || _fileRoot != null && _fileRoot != root)
          throw const FormatException('Invalid workspace binding');
        _fileRoot = root;
      }
      if (isReplyEdit(e)) {
        _lastEditIndex = index;
        _versions[e['runId']] = e['sequence'];
      }
      switch (e['type']) {
        case 'replyRegenerated':
          _replacements[e['runId']] = e;
        case 'replyDeleted':
          _deletions[e['runId']] = e;
        case 'replyRestored':
          _deletions.remove(e['runId']);
        case 'sessionCreated':
          workspace = e['workspace'];
        case 'runStarted':
          starts[e['runId']] = e;
          if (e['requestId'] != null) requests[e['requestId']] = e;
        case 'modelResponded'
            when e['purpose'] != 'compaction' && e['kind'] == 'answer':
          _answerModels[e['runId']] = e;
        case 'runFinished':
          finishes[e['runId']] = e;
        case 'jobSpawned' || 'jobFinished' || 'jobReconciled':
          jobs[e['jobId']] = e;
        case 'toolProposed' ||
            'approvalRequested' ||
            'approvalDecided' ||
            'toolStarted' ||
            'toolAttemptAborted' ||
            'toolFinished' ||
            'toolReconciled':
          // Late recovery of a grant receipt is an audit decision. It cannot
          // reopen an already finished or reconciled invocation.
          if (e['type'] == 'approvalDecided' &&
              e['recovered'] == true &&
              const {
                'toolFinished',
                'toolReconciled',
              }.contains(calls[e['toolCallId']]?['type']))
            continue;
          final id = e['toolCallId'];
          final start = calls[id];
          // Unknown results are terminal for the turn, but an effect that may
          // have run stays unresolved until the operator reconciles it.
          calls[id] =
              e['type'] == 'toolFinished' &&
                  e['result']?['status'] == 'unknown' &&
                  start?['type'] == 'toolStarted' &&
                  start?['runId'] == e['runId'] &&
                  isEffect(start!)
              ? {...start, ...e}
              : e;
      }
    }
  }
  Iterable<Json> get unresolved => calls.values.where(
    (e) =>
        e['type'] == 'toolStarted' && isEffect(e) ||
        e['type'] == 'toolFinished' &&
            e['result']?['status'] == 'unknown' &&
            isEffect(e) ||
        e['type'] == 'toolFinished' &&
            e['result']?['status'] == 'running' &&
            jobs[e['result']['jobId']]?['type'] == 'jobSpawned',
  );
  Json? spawnFor(String id) => events
      .where((e) => e['type'] == 'jobSpawned' && e['toolCallId'] == id)
      .lastOrNull;
  Json? get pause {
    final last = events
        .where(
          (e) => [
            'runStarted',
            'runPaused',
            'runResumed',
            'runFinished',
          ].contains(e['type']),
        )
        .lastOrNull;
    return last?['type'] == 'runPaused' ? last : null;
  }

  /// Identifies the exact automatic continuation, including older journals
  /// where the preceding task wait is the durable link to the request ID.
  Json? get interruptedExternalResume {
    Json? lastPause, resume;
    for (final event in events) {
      switch (event['type']) {
        case 'runPaused':
          lastPause = event;
          resume = null;
        case 'runResumed':
          resume =
              lastPause?['reason'] == 'awaitingTasks' &&
                  lastPause?['taskWait']?['hostResume'] is Json &&
                  lastPause?['runId'] == event['runId'] &&
                  event['requestId'] == externalResumeRequest(lastPause!)
              ? event
              : null;
          lastPause = null;
        case 'runStarted' || 'runFinished':
          lastPause = resume = null;
      }
    }
    return starts.containsKey(resume?['runId']) ? resume : null;
  }

  Json? get externalResumeIntervention {
    final latest = events
        .where(
          (event) => const {
            'runStarted',
            'runPaused',
            'runResumed',
            'runFinished',
            'externalResumeIntervention',
          }.contains(event['type']),
        )
        .lastOrNull;
    return latest?['interventionRequired'] == true ? latest : null;
  }

  /// A later checkpoint can wait on the same task. A durable outcome settles
  /// only the wake IDs recorded by its continuation.
  ({Set<String> settled, Set<String> pending}) get externalWakeOutcomes {
    final active = <Object?, Json>{};
    final settled = <String>{};
    for (final event in events) {
      final run = event['runId'];
      switch (event['type']) {
        case 'runResumed' when event['externalWakeIds'] is List:
          active[run] = event;
        case 'runPaused' || 'runFinished' || 'externalResumeIntervention':
          final resume = active[run];
          if (resume == null ||
              event['type'] == 'externalResumeIntervention' &&
                  event['requestId'] != resume['requestId']) {
            continue;
          }
          settled.addAll(
            (resume['externalWakeIds'] as List).whereType<String>(),
          );
          active.remove(run);
      }
    }
    return (
      settled: settled,
      pending: {
        for (final resume in active.values)
          ...(resume['externalWakeIds'] as List).whereType<String>(),
      },
    );
  }

  Iterable<Json> get unfinished =>
      starts.values.where((e) => !finishes.containsKey(e['runId']));

  /// Unfinished turns a crash left open; the current pause is not one.
  Iterable<Json> get interrupted {
    final paused = pause?['runId'];
    return unfinished.where((e) => e['runId'] != paused);
  }

  /// Calls of [runId] that asked for approval and never got a decision.
  List<Json> awaitingApproval(String runId) => [
    for (final e in calls.values)
      if (e['runId'] == runId && e['type'] == 'approvalRequested')
        {
          for (final k in const [
            'toolCallId',
            'name',
            'arguments',
            'providerId',
            'parentToolCallId',
            'argumentsError',
            'argumentsRedacted',
            'localFile',
          ])
            if (e.containsKey(k)) k: e[k],
        },
  ];

  List<Json> _undispatched(Json response) {
    final remaining = <Json>[];
    for (final call in (response['calls'] as List).cast<Json>()) {
      final latest = calls[call['toolCallId']];
      // A denied decision still needs its terminal receipt below. Never
      // dispatch a started call, even after an operator reconciles it.
      if (latest == null ||
          const {
            'toolProposed',
            'toolAttemptAborted',
            'approvalRequested',
          }.contains(latest['type']) ||
          latest['type'] == 'approvalDecided' &&
              latest['approved'] == true &&
              call['name'] != 'task_dispatch') {
        remaining.add(
          latest == null
              ? call
              : {
                  ...call,
                  'arguments': latest['arguments'],
                  if (latest['argumentsRedacted'] == true)
                    'argumentsRedacted': true,
                },
        );
      }
    }
    return remaining;
  }

  /// Closes turns a crash left open. A turn that stopped at an approval
  /// nobody answered is paused instead, so resuming it asks again and only
  /// an explicit decision runs the call.
  Iterable<Json> recoveryRecords() sync* {
    if (unresolved.isNotEmpty) throw StateError('Unresolved effect');
    final last = interrupted.lastOrNull?['runId'];
    final resume = interruptedExternalResume;
    for (final run in interrupted) {
      final rows = events.where((e) => e['runId'] == run['runId']);
      // A committed cancellation ends the active attempt even if the
      // process died before an approval could turn into a checkpoint.
      final cancel = rows
          .toList()
          .reversed
          .takeWhile(
            (e) => e['type'] != 'runResumed' && e['type'] != 'runStarted',
          )
          .where((e) => e['type'] == 'cancelRequested')
          .lastOrNull;
      final external =
          cancel == null && resume != null && resume['runId'] == run['runId'];
      final intervention = external
          ? {'interventionRequired': true, 'requestId': resume['requestId']}
          : const <String, dynamic>{};
      final canResume = cancel == null && run['runId'] == last;
      final awaiting = canResume
          ? awaitingApproval(run['runId'])
          : const <Json>[];
      // Only a host-bound response is a complete dispatch checkpoint.
      // Legacy response calls have no local IDs and must not be inferred.
      final response = rows
          .where(
            (row) =>
                row['type'] == 'modelResponded' &&
                row['purpose'] != 'compaction' &&
                row['sessionId'] == run['sessionId'],
          )
          .lastOrNull;
      final remaining = response?['successDependencies'] is Json && canResume
          ? _undispatched(response!)
          : awaiting;
      for (final start in rows) {
        String? end, key;
        Json extra = {};
        switch (start['type']) {
          case 'budgetReserved':
            if (rows.any(
              (e) =>
                  e['reservationId'] == start['reservationId'] &&
                  ['budgetSettled', 'budgetReleased'].contains(e['type']),
            ))
              continue;
            end = 'budgetSettled';
            key = 'reservationId';
            extra = {
              'actual': {
                'tokens': start['tokens'],
                if (start['costMicros'] != null)
                  'costMicros': start['costMicros'],
              },
              'bound': 'estimate',
            };
          case 'compactionStarted':
            if (rows.any(
              (e) =>
                  e['compactionId'] == start['compactionId'] &&
                  [
                    'compactionFailed',
                    'compactionCommitted',
                    'compactionSkipped',
                  ].contains(e['type']),
            ))
              continue;
            end = 'compactionFailed';
            key = 'compactionId';
          case 'questionAsked':
            if (rows.any(
              (e) =>
                  e['questionId'] == start['questionId'] &&
                  ['questionAnswered', 'questionClosed'].contains(e['type']),
            ))
              continue;
            end = 'questionClosed';
            key = 'questionId';
          case 'modelRequested' when start['attemptId'] != null:
            if (rows.any(
              (e) =>
                  e['attemptId'] == start['attemptId'] &&
                  [
                    'modelResponded',
                    'modelAttemptAborted',
                    'modelAttemptFailed',
                  ].contains(e['type']),
            ))
              continue;
            end = 'modelAttemptAborted';
            key = 'attemptId';
        }
        if (end != null)
          yield {
            'runId': run['runId'],
            'type': end,
            key!: start[key],
            'reason': 'interrupted',
            'recovered': true,
            ...extra,
          };
      }
      for (final e in calls.values.where((e) => e['runId'] == run['runId'])) {
        if (['toolFinished', 'toolReconciled'].contains(e['type'])) continue;
        if (remaining.any((a) => a['toolCallId'] == e['toolCallId'])) continue;
        final status = cancel != null
            ? 'cancelled'
            : switch (e['type']) {
                'toolProposed' => 'notStarted',
                'approvalDecided' when e['approved'] == false => 'denied',
                _ => 'interrupted',
              };
        yield {
          ...e,
          'type': 'toolFinished',
          'result': {
            'status': status,
            if (status == 'denied')
              for (final field in ['feedback', 'reason'])
                if (e[field] != null) field: e[field],
          },
          'recovered': true,
        };
      }
      if (remaining.isNotEmpty) {
        final roleBindings = <String, String>{
          for (final call in remaining)
            if ((calls[call['toolCallId']]?['taskRoleBinding'] ??
                    response?['taskRoleBindings']?[call['toolCallId']])
                case final String binding)
              call['toolCallId'] as String: binding,
        };
        yield {
          'runId': run['runId'],
          'type': 'runPaused',
          'reason': awaiting.isNotEmpty
              ? 'awaitingApproval'
              : 'pendingToolCalls',
          ...intervention,
          'recovered': true,
          'checkpoint': {
            if (roleBindings.isNotEmpty) 'taskRoleBindings': roleBindings,
            'next': {
              'kind': 'toolCalls',
              'calls': remaining,
              'toolCallIds': [for (final c in remaining) c['toolCallId']],
            },
          },
        };
        continue;
      }
      yield {
        'runId': run['runId'],
        'type': 'runFinished',
        'status': cancel == null ? 'interrupted' : 'cancelled',
        if (cancel != null) 'requestId': cancel['requestId'],
        if (external) 'reason': 'externalResumeInterrupted',
        ...intervention,
        'recovered': true,
      };
    }
  }

  List<Json> modelHistory({
    Json? Function(Json)? restoreContinuation,
    List<Json> checkpointCalls = const [],
    String? beforeRunId,
    bool includeTools = true,
  }) {
    final effective = effectiveEvents.toList();
    final resultsById = {
      for (final row in effective)
        if (row['type'] == 'toolFinished' || row['type'] == 'toolReconciled')
          row['toolCallId']: row,
    };
    final history = <Json>[], group = <Json>[];
    final seen = <String>{};
    // Older deadline checkpoints wrote a skipped result for an unstarted call.
    final retrying = (pause?['checkpoint']?['next']?['toolCallIds'] as List?)
        ?.toSet();
    // A signed provider response is indivisible. The checkpoint can also
    // contain calls that had not reached toolProposed at the time of pause.
    final pending = {
      for (final call in checkpointCalls) call['toolCallId']: call,
    };
    int? expectedCalls;
    var recoveredApproval = false, boundResponse = false;
    String? preamble;
    Json? continuation;
    void flush() {
      if (!includeTools || group.isEmpty) return;
      final messages = <Json>[], results = <Json>[];
      for (final proposed in group) {
        final id = proposed['toolCallId'];
        // The task checkpoint carries the effective post-hook request.
        // The assistant message must retain the provider's original call.
        final call = boundResponse || proposed['name'] == 'task_dispatch'
            ? proposed
            : pending[id] ?? proposed;
        final latest = calls[id];
        final result =
            latest?['type'] == 'toolFinished' ||
                latest?['type'] == 'toolReconciled'
            ? resultsById[id]
            : null;
        if (!pending.containsKey(id) &&
            (result == null ||
                retrying?.contains(call['toolCallId']) == true ||
                !['toolFinished', 'toolReconciled'].contains(result['type'])))
          continue;
        final payload = {
          'name': call['name'],
          'arguments': call['arguments'],
          if (call['argumentsRedacted'] == true) 'argumentsRedacted': true,
          // A null provider ID is intentional (e.g. Gemini). Only pre-ID
          // journals use the local identifier as their wire fallback.
          'providerId': call.containsKey('providerId')
              ? call['providerId']
              : call['toolCallId'],
          'toolCallId': call['toolCallId'],
          if (call['parentToolCallId'] != null)
            'parentToolCallId': call['parentToolCallId'],
        };
        messages.add(payload);
        if (!pending.containsKey(id)) {
          final message = {
            'role': 'tool',
            ...payload,
            'result': result!['result'],
          };
          if (result['result']?['status'] == 'skipped' &&
              !result.containsKey('arguments')) {
            message.remove('arguments');
            message['name'] = result['name'];
          }
          results.add(message);
        }
      }
      final partial = expectedCalls != null && messages.length != expectedCalls;
      if (messages.isNotEmpty && partial && !recoveredApproval) {
        // A permanent interruption may leave only a prefix of a signed
        // response. Never send an unmatched function call or invent results.
        history.add({
          'role': 'assistant',
          'text': [
            if (preamble != null) preamble,
            for (final result in results)
              jsonEncode({
                'tool': result['name'],
                'arguments': result['arguments'],
                'result': result['result'],
              }),
          ].join('\n'),
        });
      } else if (messages.isNotEmpty)
        history.addAll([
          {
            'role': 'assistant',
            // An approval recovered after a crash can resume a known
            // prefix only. Keep that prefix unsigned on every later replay.
            if (!partial && continuation != null) 'continuation': continuation,
            if (preamble != null) 'preamble': preamble,
            'calls': messages,
          },
          ...results,
        ]);
      group.clear();
    }

    for (final event in effective) {
      if (beforeRunId != null &&
          event['type'] == 'runStarted' &&
          event['runId'] == beforeRunId) {
        break;
      }
      switch (event['type']) {
        case 'runStarted':
          flush();
          recoveredApproval = false;
          expectedCalls = null;
          boundResponse = false;
          preamble = null;
          continuation = null;
          history.add({
            'role': 'user',
            'text': event['message'],
            if (event['images'] is List) 'images': event['images'],
          });
        case 'inputApplied':
          flush();
          history.add(renderInput(event));
        case 'modelResponded':
          if (event['purpose'] == 'compaction') continue;
          flush();
          recoveredApproval = false;
          expectedCalls = (event['calls'] as List?)?.length;
          boundResponse = event['successDependencies'] is Json;
          if (includeTools && boundResponse) {
            for (final call in (event['calls'] as List).cast<Json>()) {
              if (seen.add(call['toolCallId'])) group.add(call);
            }
          }
          continuation = includeTools ? restoreContinuation?.call(event) : null;
          preamble =
              event['kind'] == 'call' &&
                  event['content'] is String &&
                  event['content'] != ''
              ? event['content']
              : null;
        case 'runPaused':
          if (event['recovered'] == true &&
              event['reason'] == 'awaitingApproval') {
            recoveredApproval = true;
          }
        case 'toolProposed' || 'toolFinished' || 'toolReconciled':
          if (includeTools && seen.add(event['toolCallId'])) group.add(event);
        case 'runFinished':
          flush();
          if (event['answer'] != null)
            history.add({'role': 'assistant', 'text': event['answer']});
      }
    }
    for (final call in checkpointCalls) {
      if (seen.add(call['toolCallId'])) group.add(call);
    }
    flush();
    return history;
  }
}
