import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'credential_redaction.dart' show isCredentialText, redactedCredential;
import 'orchestrator.dart' show WorkItemWriter;
import 'policy.dart' show permissionModes;
import 'policy_host.dart' show digest;
import 'private_file.dart';
import 'runtime.dart';
import 'storage.dart';
import 'src/graph_files.dart';

part 'src/team_journal.dart';

enum TaskState {
  queued,
  dispatching,
  running,
  waitingApproval,
  waitingInput,
  succeeded,
  failed,
  timedOut,
  cancelled;

  String get wire => switch (this) {
    waitingApproval => 'waiting_approval',
    waitingInput => 'waiting_input',
    timedOut => 'timed_out',
    _ => name,
  };

  bool get terminal => index >= succeeded.index;
  bool get intervention => this == waitingApproval || this == waitingInput;

  bool permits(TaskState next) => switch (this) {
    queued => next == dispatching || next == cancelled,
    dispatching =>
      next == running ||
          next == failed ||
          next == timedOut ||
          next == cancelled,
    running => next.intervention || next.terminal,
    waitingApproval || waitingInput => next == running || next == cancelled,
    _ => false,
  };
}

enum TaskWorkspaceMode {
  inheritReadonly('inherit_readonly'),
  worktree('worktree'),
  remote('remote');

  const TaskWorkspaceMode(this.wire);
  final String wire;
}

const subagentRoleNamePattern = r'[a-z0-9][a-z0-9_-]{0,31}';

String _safeTaskTitle(String title) =>
    isCredentialText(title) ? redactedCredential : title;

const workItemReviewPrompt = 'Review the work item.';

enum WorkItemAction { claim, review, rework }

/// An optional association on a regular task admission.
final class TaskWorkItem {
  TaskWorkItem._(
    this.id,
    this.action,
    this.reviewer,
    this.taskId,
    this.sequence,
  );

  factory TaskWorkItem.parse(Object? value) {
    if (value is! Json ||
        value['id'] is! String ||
        _itemId.stringMatch(value['id']) != value['id']) {
      throw ToolFailure('invalidWorkItem');
    }
    final id = value['id'] as String;
    return switch (value) {
      {'action': 'claim', 'reviewer': final String reviewer}
          when value.length == 3 =>
        TaskWorkItem._(id, WorkItemAction.claim, reviewer, null, null),
      {
        'action': 'review' || 'rework',
        'taskId': final String taskId,
        'sequence': final int sequence,
      }
          when value.length == 4 &&
              _taskId.stringMatch(taskId) == taskId &&
              sequence > 0 =>
        TaskWorkItem._(
          id,
          value['action'] == 'review'
              ? WorkItemAction.review
              : WorkItemAction.rework,
          null,
          taskId,
          sequence,
        ),
      _ => throw ToolFailure('invalidWorkItem'),
    };
  }

  static final _itemId = RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}$');
  static final _taskId = RegExp(r'^[a-f0-9]{32}$');

  final String id;
  final WorkItemAction action;
  final String? reviewer, taskId;
  final int? sequence;

  Json toJson() => {
    'id': id,
    'action': action.name,
    if (reviewer != null) 'reviewer': reviewer,
    if (taskId != null) 'taskId': taskId,
    if (sequence != null) 'sequence': sequence,
  };

  String get _key => digest({
    'workItem': id,
    'action': action.name,
    if (action == WorkItemAction.review) 'taskId': taskId,
  });

  bool references(TaskRecord task) =>
      taskId == task.id && sequence == task.sequence;
}

final class TaskRequest {
  TaskRequest(Json args, {required String defaultKey})
    : target = switch (args['target']) {
        final String value => value,
        _ => throw ToolFailure('invalidTaskTarget'),
      },
      title = args['title'] as String,
      prompt = args['prompt'] as String,
      workspaceMode = TaskWorkspaceMode.values.singleWhere(
        (mode) => mode.wire == args['workspaceMode'],
        orElse: () => throw ToolFailure('invalidWorkspaceMode'),
      ),
      idempotencyKey = args['idempotencyKey'] as String? ?? defaultKey,
      pollIntervalMs = (args['watch'] as Json?)?['pollIntervalMs'] as int?,
      deadlineMs = (args['watch'] as Json?)?['deadlineMs'] as int?,
      stallAfterMs = (args['watch'] as Json?)?['stallAfterMs'] as int?,
      outputSchema = args['outputSchema'] == null
          ? null
          : jsonDecode(jsonEncode(args['outputSchema'])) as Json,
      requestedPermissionMode = args['permissionMode'] as String?,
      workItem = args['workItem'] == null
          ? null
          : TaskWorkItem.parse(args['workItem']),
      openSession = args['openSession'] as bool? ?? false,
      subagentSessionId = args['subagentSessionId'] as String? {
    final item = workItem;
    if (item != null &&
        (workspaceMode != TaskWorkspaceMode.inheritReadonly ||
            usesSubagentSession ||
            args.containsKey('idempotencyKey') ||
            outputSchema != null ||
            item.action == WorkItemAction.review &&
                (prompt != workItemReviewPrompt ||
                    requestedPermissionMode != null))) {
      throw ToolFailure('invalidWorkItemTask');
    }
    final sessionId = subagentSessionId;
    if (sessionId != null &&
        (openSession || !RegExp(r'^[a-f0-9]{32}$').hasMatch(sessionId))) {
      throw ToolFailure('invalidSubagentSession');
    }
    if (!RegExp(
      '^(subagent:$subagentRoleNamePattern|(?:cli|acp|mcp):[a-zA-Z0-9_-]+)\$',
    ).hasMatch(target)) {
      throw ToolFailure('invalidTaskTarget');
    }
    if (title.trim().isEmpty ||
        title.length > 256 ||
        prompt.trim().isEmpty ||
        idempotencyKey.isEmpty ||
        idempotencyKey.length > 256 ||
        [
          pollIntervalMs,
          deadlineMs,
          stallAfterMs,
        ].any((n) => n != null && n < 1)) {
      throw ToolFailure('invalidTaskRequest');
    }
  }

  final String target, title, prompt, idempotencyKey;
  final TaskWorkspaceMode workspaceMode;
  final int? pollIntervalMs, deadlineMs, stallAfterMs;
  final Json? outputSchema;
  final TaskWorkItem? workItem;
  final String? requestedPermissionMode;
  final bool openSession;
  final String? subagentSessionId;

  bool get usesSubagentSession => openSession || subagentSessionId != null;

  String get fingerprint => digest({
    'target': target,
    'title': title,
    'prompt': prompt,
    'workspaceMode': workspaceMode.wire,
    'pollIntervalMs': pollIntervalMs,
    'deadlineMs': deadlineMs,
    'stallAfterMs': stallAfterMs,
    'outputSchema': outputSchema,
    'permissionMode': requestedPermissionMode,
    if (workItem case final item?) 'workItem': item.toJson(),
    if (openSession) 'openSession': true,
    if (subagentSessionId != null) 'subagentSessionId': subagentSessionId,
  });
}

// The admission belongs to a run, but reuse is scoped to the session
// and parent. Keep the same comparison for live and journaled receipts.
typedef DispatchIdentity = ({
  String owner,
  String? parent,
  String key,
  String fingerprint,
});

extension TaskDispatch on TaskRequest {
  String get _keyDigest => workItem?._key ?? digest({'key': idempotencyKey});

  DispatchIdentity identity(String owner, String? parent) =>
      (owner: owner, parent: parent, key: _keyDigest, fingerprint: fingerprint);

  TaskRecord? previous(TaskStore store, String owner, String? parent) =>
      store._findKey(owner, parent, _keyDigest);

  TaskRecord? existing(TaskStore store, String owner, String? parent) {
    final previous = this.previous(store, owner, parent);
    if (previous != null && !identity(owner, parent).matches(previous._data)) {
      throw ToolFailure('taskIdempotencyConflict');
    }
    return previous;
  }
}

extension DispatchReceipt on DispatchIdentity {
  bool matches(Json data) =>
      data['sessionId'] == owner &&
      data['parentTaskId'] == parent &&
      data['idempotencyKey'] == key &&
      data['requestDigest'] == fingerprint;
}

final class TaskRecord {
  TaskRecord._(this._data, this.state, this.sequence);

  bool get teamMember => _data['teamMember'] == true;

  static TaskRecord read(Json row) => TaskRecord._(
    row['task'] as Json,
    TaskState.values.singleWhere((state) => state.wire == row['state']),
    row['sequence'] as int,
  );

  final Json _data;
  final TaskState state;
  final int sequence;
  String get id => _data['taskId'] as String;
  String get owner => _data['sessionId'] as String;
  TaskWorkItem? get workItem =>
      _data['workItem'] == null ? null : TaskWorkItem.parse(_data['workItem']);
  String get target => _data['target'] as String;
  String? get workItemReviewerBinding =>
      _data['workItemReviewerBinding'] as String?;
  Json? get workItemReview => switch (_data['workItemReview']) {
    final Json review => Map.unmodifiable(review),
    _ => null,
  };
  String? get reason => _data['reason'] as String?;
  String get title => _safeTaskTitle(_data['taskTitle'] as String);
  String get rootRunId => _data['rootRunId'] as String;
  String? get externalWatchId => _data['externalWatchId'] as String?;
  int get externalWakeSerial => _data['externalWakeSerial'] as int? ?? 0;
  String? get parentTaskId => _data['parentTaskId'] as String?;
  String? get subagentSessionId => _data['subagentSessionId'] as String?;
  int? get subagentSessionTurn => _data['subagentSessionTurn'] as int?;
  String? get subagentSessionBinding =>
      _data['subagentSessionBinding'] as String?;
  bool get subagentSessionClosed => _data['subagentSessionClosed'] == true;
  String? get textOutput => switch (_data['output']) {
    final String output => output,
    _ => null,
  };
  DateTime? get deadlineAt => DateTime.tryParse(_data['deadlineAt'] ?? '');
  Json get _projection => {
    ..._data,
    'taskTitle': title,
    'state': state.wire,
    'sequence': sequence,
  };
  Json toJson() => jsonDecode(jsonEncode(_projection)) as Json;
}

// A wait is an attachment to one admission, not a new dispatch request.
// Store only the routing evidence, never the prompt or the raw key.
extension WaitingTask on TaskRecord {
  Json get dispatchBinding => {
    for (final field in const [
      'taskId',
      'sessionId',
      'parentTaskId',
      'rootRunId',
      'runId',
      'idempotencyKey',
      'requestDigest',
    ])
      field: _data[field],
  };

  bool matchesWait(Json wait, DispatchIdentity request) {
    final binding = wait['dispatch'];
    if (wait['taskIds'] case [final String expected] when expected == id) {
      return request.matches(_data) &&
          (!wait.containsKey('dispatch') ||
              binding is Json &&
                  dispatchBinding.entries.every(
                    (e) => binding[e.key] == e.value,
                  ));
    }
    return false;
  }
}

// Controlled receipts supply versioned evidence to later tasks. Preserve the
// admission and stop the history at its first terminal row.
bool _validWorkItemAppend(TaskRecord? previous, TaskRecord next) {
  final item = next.workItem;
  if (item == null) {
    return previous?.workItem == null &&
        !next._data.containsKey('workItemReview') &&
        !next._data.containsKey('workItemReviewerBinding');
  }
  if (previous != null &&
      (previous.workItem == null ||
          previous.state.terminal ||
          _admissionDigest(previous) != _admissionDigest(next))) {
    return false;
  }
  for (final field in const ['executor', 'permissionMode', 'childRunId']) {
    if (previous?._data.containsKey(field) == true &&
        previous!._data[field] != next._data[field]) {
      return false;
    }
  }
  final verdict = next._data['workItemReview'];
  final output = next._data['output'];
  if (next.state != TaskState.succeeded)
    return verdict == null && output == null;
  if (item.action != WorkItemAction.review) {
    return verdict == null && output is String && output.trim().isNotEmpty;
  }
  return output == null &&
      verdict is Json &&
      verdict.length == 2 &&
      const {'approve', 'return'}.contains(verdict['decision']) &&
      verdict['reason'] is String &&
      (verdict['reason'] as String).trim().isNotEmpty;
}

String _admissionDigest(TaskRecord task) => digest({
  for (final entry in task._data.entries)
    if (!const {
      'executor',
      'permissionMode',
      'childRunId',
      'approval',
      'input',
      'interventionSequence',
      'progress',
      'status',
      'reason',
      'retryable',
      'output',
      'workItemReview',
    }.contains(entry.key))
      entry.key: entry.value,
});

bool _validTeamTaskAppend(TaskRecord? previous, TaskRecord next) {
  if (next.teamMember &&
      (next._data.containsKey('executor') &&
              next._data['executor'] != next.target ||
          next._data.containsKey('childRunId') &&
              next._data['childRunId'] is! String)) {
    return false;
  }
  if (next._data.containsKey('teamStopped') &&
      (!next.teamMember ||
          next._data['teamStopped'] != true ||
          previous == null)) {
    return false;
  }
  final mode = next._data['permissionMode'];
  if (next.teamMember &&
      (next._data.containsKey('permissionMode') &&
              !permissionModes.contains(mode) ||
          (next.state == TaskState.dispatching ||
                  next.state == TaskState.running ||
                  next._data.containsKey('executor')) &&
              mode == null ||
          previous?._data['permissionMode'] != null &&
              previous!._data['permissionMode'] != mode)) {
    return false;
  }
  if (previous == null) return true;
  if (previous._data['teamStopped'] == true &&
      next._data['teamStopped'] != true) {
    return false;
  }
  if (previous.teamMember != next.teamMember) return false;
  if (!previous.teamMember) return true;
  return const [
        'target',
        'roleBinding',
        'workspace',
        'fileRoot',
        'workspaceMode',
        'sessionId',
        'runId',
        'rootRunId',
        'parentTaskId',
        'requestDigest',
      ].every((key) => previous._data[key] == next._data[key]) &&
      (previous._data['childRunId'] == null ||
          previous._data['childRunId'] == next._data['childRunId']);
}

const _ledgerMarkers = {'task', 'teamEvent', 'childTask', 'budgetRun'};

String _ledgerKind(Json row) {
  final markers = row.keys.where(_ledgerMarkers.contains).toList();
  if (markers.length != 1) {
    throw const FormatException('Ambiguous task journal row');
  }
  return markers.single;
}

TaskRecord _restoreTaskRow(String id, TaskRecord? previous, Json row) {
  if (_ledgerKind(row) != 'task' || row['task'] is! Json) {
    throw const FormatException('Invalid task record');
  }
  final task = TaskRecord.read(row);
  try {
    if (row['schemaVersion'] == 1 &&
        task.id == id &&
        task.sequence == (previous?.sequence ?? 0) + 1 &&
        (previous == null
            ? task.state == TaskState.queued
            : previous.state == task.state ||
                  previous.state.permits(task.state)) &&
        _validWorkItemAppend(previous, task) &&
        _validTeamTaskAppend(previous, task)) {
      return task;
    }
  } on ToolFailure {
    // An invalid work-item association has the same status as a broken chain.
  }
  throw const FormatException('Invalid task history');
}

// Use the same cross-receipt checks for admission, recovery and aggregation.
void validateWorkItemHistory(List<TaskRecord> records) {
  Never invalid() => throw const FormatException('Invalid work item history');
  final claim = records
      .where((task) => task.workItem!.action == WorkItemAction.claim)
      .singleOrNull;
  final reviewer = claim?.workItem?.reviewer;
  final reviewerBinding = claim?.workItemReviewerBinding;
  if (claim == null ||
      reviewer == null ||
      reviewer == claim.target ||
      reviewerBinding == null ||
      reviewerBinding.isEmpty) {
    invalid();
  }
  final revisions = records.where(
    (task) => task.workItem!.action == WorkItemAction.rework,
  );
  if (revisions.length > 1) invalid();
  final revision = revisions.singleOrNull;
  final deliveries = {
    claim.id: claim,
    if (revision != null) revision.id: revision,
  };
  final reviews = <String, TaskRecord>{};
  Object? workspace(TaskRecord task) =>
      task._data['fileRoot'] ?? task._data['workspace'];

  for (final task in records) {
    final data = task._data;
    final item = task.workItem!;
    final binding = data['roleBinding'];
    if (task.owner != claim.owner ||
        task.parentTaskId != null ||
        item.id != claim.workItem!.id ||
        data['workspaceMode'] != TaskWorkspaceMode.inheritReadonly.wire ||
        workspace(task) != workspace(claim) ||
        binding is! String ||
        binding.isEmpty ||
        (data.containsKey('executor') && data['executor'] != task.target) ||
        (task.state == TaskState.succeeded &&
            (data['executor'] != task.target ||
                data['childRunId'] is! String))) {
      invalid();
    }
    if (item.action != WorkItemAction.review) continue;
    final delivery = deliveries[item.taskId];
    if (task.target != reviewer ||
        binding != reviewerBinding ||
        (data.containsKey('permissionMode') &&
            data['permissionMode'] != 'plan') ||
        delivery == null ||
        delivery.state != TaskState.succeeded ||
        !item.references(delivery) ||
        reviews.containsKey(delivery.id)) {
      invalid();
    }
    reviews[delivery.id] = task;
  }

  if (revision != null) {
    final firstReview = reviews[claim.id];
    if (revision.target != claim.target ||
        revision._data['roleBinding'] != claim._data['roleBinding'] ||
        firstReview == null ||
        firstReview.workItemReview?['decision'] != 'return' ||
        !revision.workItem!.references(firstReview)) {
      invalid();
    }
  }
}

/// The ledger is authoritative. The index is a replaceable projection.
/// One engine owns the store, including when several clients use its daemon.
/// Current team projection, rebuilt once on journal open and updated by the
/// exclusive writer. The orchestrator receives it through its writer token.
final class TeamState {
  final items = <String, Json>{};
  final mail = <String, Json>{};
  final acknowledgements = <String>{};
  final processing = <String, Json>{};
  final deliveryOwners = <String, String>{};

  void _apply(Json event) {
    if (event['item'] case final Json item) {
      items[item['id'] as String] = item;
    } else if (event['message'] case final Json message) {
      mail[message['id'] as String] = message;
    } else if (event['deliveries'] case final Json deliveries) {
      deliveryOwners.addAll(deliveries.cast<String, String>());
    } else if (event['processing'] case final Json receipt) {
      processing[receipt['id'] as String] = receipt;
    } else {
      acknowledgements.add(event['ack'] as String);
    }
  }
}

final class TaskStore {
  // Keep all journals, budget files and the index under the same canonical
  // directory as the lock, even if the caller's store alias is redirected.
  static Directory _openDirectory(Directory store) {
    final tasks = Directory(p.join(store.path, 'tasks'))
      ..createSync(recursive: true);
    return Directory(tasks.resolveSymbolicLinksSync());
  }

  TaskStore(Directory store, {WorkItemWriter? workItemWriter})
    : _directory = _openDirectory(store),
      _workItemWriter = workItemWriter,
      _buffer = null {
    _lock = lockGraphDirectory(directory.path);
    if (_lock == null)
      throw UnsupportedError('Task store locking is unavailable');
    try {
      for (final entry
          in directory.listSync(followLinks: false).whereType<Directory>()) {
        final id = p.basename(entry.path);
        if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) continue;
        final file = _journal(id);
        if (!file.existsSync()) continue;
        for (final row in readTaskRows(file)) {
          _restore(id, row);
          if (_records[id]!.teamMember) _legacyTeamFiles.add(id);
        }
      }
      final team = _teamJournal;
      if (team.existsSync()) {
        // A failed creation may have left a file without private permissions.
        restrictPrivateFile(team);
        for (final row in readTaskRows(team)) {
          switch (_ledgerKind(row)) {
            case 'teamEvent':
              _restoreTeamRow(row);
            case 'task':
              final task = row['task'];
              if (task is! Json ||
                  task['taskId'] is! String ||
                  task['teamMember'] != true ||
                  _legacyTeamFiles.contains(task['taskId'])) {
                throw const FormatException('Invalid ordered team task');
              }
              _restore(task['taskId'] as String, row);
            default:
              throw const FormatException('Invalid ordered team row');
          }
        }
      }
      _validateRestoredWorkItems();
      _snapshot();
    } catch (_) {
      close();
      rethrow;
    }
  }

  final Directory? _directory;
  Directory get directory => _directory ?? (throw StateError('Hosted tasks'));
  final JournalBuffer? _buffer;
  final WorkItemWriter? _workItemWriter;
  bool get hosted => _buffer != null;
  final childHeads = <String, Json>{};
  final budgets = <String, List<Json>>{};
  // The public projection defers settlements until commit. Ordering checks
  // must also see rows already staged for append.
  final _budgetRunsWithRows = <String>{};
  final _teamPending = <String, TeamState>{};
  final _teamCommitted = <String, TeamState>{};
  final _teamTaskIds = <String>{};
  final _legacyTeamFiles = <String>{};

  void _indexTeamEvent(Json event) {
    final session = event['session'] as String;
    _teamPending.putIfAbsent(session, TeamState.new)._apply(event);
    afterCommit(
      () => _teamCommitted.putIfAbsent(session, TeamState.new)._apply(event),
    );
    if (event['item'] case final Json item) {
      if (item['holder'] case final String id) _teamTaskIds.add(id);
      if (item['reviewTaskId'] case final String id) _teamTaskIds.add(id);
    }
    if (event['message'] case final Json message) {
      if (message['senderTaskId'] case final String id) _teamTaskIds.add(id);
    }
    if (event['deliveries'] case final Json deliveries) {
      _teamTaskIds.addAll(deliveries.values.cast<String>());
    }
  }

  TeamState teamState(
    String session,
    WorkItemWriter writer, {
    required bool committed,
  }) {
    _verifyTeamWriter(writer);
    return (committed ? _teamCommitted : _teamPending)[session] ?? TeamState();
  }

  void _verifyTeamWriter(WorkItemWriter writer) {
    if (!identical(writer, _workItemWriter)) {
      throw StateError('Team events require the orchestrator writer');
    }
  }

  static Json _teamEvent(Object? value) {
    if (value is! Json || value['session'] is! String) {
      throw const FormatException('Invalid team event');
    }
    return _teamFreeze(value) as Json;
  }

  static Object? _teamFreeze(Object? value) => switch (value) {
    Json object => Map<String, dynamic>.unmodifiable(
      object.map((key, entry) => MapEntry(key, _teamFreeze(entry))),
    ),
    List array => List.unmodifiable(array.map(_teamFreeze)),
    _ => value,
  };

  void _restoreTeamRow(Json row) {
    if (_ledgerKind(row) != 'teamEvent' || row.length != 1) {
      throw const FormatException('Invalid team journal row');
    }
    final event = _teamEvent(row['teamEvent']);
    _validateTeamEvent(event);
    _indexTeamEvent(event);
  }

  void _validateTeamEvent(Json event) {
    final owner = event['session'] as String;
    final state = _teamPending[owner] ?? TeamState();
    _checkTeamEvent(
      event,
      state,
      (id) => _legacyTeamFiles.contains(id) ? null : lookup(id),
    );
  }

  void _validateChildRow(Json row) {
    if (_ledgerKind(row) != 'childTask' ||
        row['childTask'] is! String ||
        row['type'] is! String) {
      throw const FormatException('Invalid child journal row');
    }
    final id = row['childTask'] as String;
    final task = _records[id];
    if (task == null ||
        task.state.terminal ||
        row['sequence'] != (childHeads[id]?['sequence'] ?? 0) + 1 ||
        row['runId'] is! String ||
        row['runId'] != task._data['childRunId']) {
      throw const FormatException('Invalid child journal binding');
    }
  }

  void recordChildEvent(Json row, WorkItemWriter writer) {
    _verifyTeamWriter(writer);
    final snapshot = _teamFreeze(row) as Json;
    _validateChildRow(snapshot);
    _buffer!.add(snapshot);
    childHeads[snapshot['childTask'] as String] = snapshot;
  }

  static final _budgetRunId = RegExp(r'^[a-f0-9]{32}$');

  static void _validateBudgetRow(Json row, {required bool first}) {
    final run = row['budgetRun'];
    if (_ledgerKind(row) != 'budgetRun' || run is! String) {
      throw const FormatException('Invalid budget journal row');
    }
    if (row['type'] == 'taskTreeOpened') {
      // A task journal can commit before its session records taskTreeBound.
      // Retrying that binding may append another zero-cost marker.
      final version = row['schemaVersion'];
      if (row.length != 3 ||
          version is! int ||
          version != 1 ||
          !_budgetRunId.hasMatch(run)) {
        throw const FormatException('Invalid budget journal row');
      }
      return;
    }
    bool nonnegative(Object? value) => value is int && value >= 0;
    final actual = row['actual'];
    final charge =
        actual is Json &&
        nonnegative(actual['tokens']) &&
        (!actual.containsKey('costMicros') ||
            nonnegative(actual['costMicros']));
    final carry = row['carryForward'] == true;
    final valid = carry
        ? first &&
              row.length == 5 &&
              row['schemaVersion'] == 1 &&
              row['type'] == 'budgetSettled' &&
              !row.containsKey('reservationId') &&
              charge &&
              actual.length == 2 &&
              nonnegative(actual['costMicros']) &&
              (actual['tokens'] > 0 || actual['costMicros'] > 0)
        : !row.containsKey('carryForward') &&
              row['reservationId'] is String &&
              switch (row['type']) {
                'budgetReserved' =>
                  nonnegative(row['tokens']) &&
                      (!row.containsKey('costMicros') ||
                          nonnegative(row['costMicros'])),
                'budgetSettled' => charge,
                'budgetReleased' => true,
                _ => false,
              };
    if (!valid) {
      throw const FormatException('Invalid budget journal row');
    }
  }

  File get _teamJournal => File(p.join(directory.path, 'team.jsonl'));

  void appendTeamEvent(Json data, WorkItemWriter writer) {
    _verifyTeamWriter(writer);
    _checkTeamAppend();
    final snapshot = _teamEvent(data);
    _validateTeamEvent(snapshot);
    final event = {'teamEvent': snapshot};
    if (_buffer case final buffer?) {
      buffer.add(event);
    } else {
      if (_lock == null) throw StateError('Task store is closed');
      _appendTeamLine(jsonEncode(event));
    }
    _indexTeamEvent(snapshot);
  }

  (HostFailure, StackTrace)? _teamAppendFailure;

  void _checkTeamAppend() {
    if (_teamAppendFailure case final failure?) {
      Error.throwWithStackTrace(failure.$1, failure.$2);
    }
  }

  void _appendTeamLine(String encoded) {
    _checkTeamAppend();
    try {
      final file = _teamJournal;
      if (!file.existsSync()) {
        file.createSync(exclusive: true);
        restrictPrivateFile(file);
      }
      file.writeAsStringSync('$encoded\n', mode: FileMode.append, flush: true);
    } catch (error, stack) {
      // Even when a complete line reached disk, its outcome is unknown to
      // this writer. Only replay under a new lease can settle the result.
      final failure = HostFailure('teamJournal', error);
      _teamAppendFailure = (failure, stack);
      onFailure?.call(failure, stack);
      Error.throwWithStackTrace(failure, stack);
    }
  }

  TaskStore.stored(JournalBuffer journal, {WorkItemWriter? workItemWriter})
    : _directory = null,
      _workItemWriter = workItemWriter,
      _buffer = journal {
    for (final row in journal.rows) {
      switch (_ledgerKind(row)) {
        case 'teamEvent':
          _restoreTeamRow(row);
        case 'childTask':
          final snapshot = _teamFreeze(row) as Json;
          _validateChildRow(snapshot);
          childHeads[snapshot['childTask'] as String] = snapshot;
        case 'budgetRun':
          final snapshot = _teamFreeze(row) as Json;
          final run = snapshot['budgetRun'];
          _validateBudgetRow(
            snapshot,
            first: !_budgetRunsWithRows.contains(run),
          );
          _budgetRunsWithRows.add(run as String);
          budgets.putIfAbsent(run, () => []).add(snapshot);
        case 'task':
          final task = row['task'];
          if (task is! Json || task['taskId'] is! String) {
            throw const FormatException('Invalid task record');
          }
          _restore(task['taskId'] as String, row);
      }
    }
    _validateRestoredWorkItems();
  }

  void _validateRestoredWorkItems() {
    final items = <(String, String), List<TaskRecord>>{};
    for (final task in _records.values) {
      if (task.workItem case final item?) {
        items.putIfAbsent((task.owner, item.id), () => []).add(task);
      }
    }
    for (final receipts in items.values) {
      validateWorkItemHistory(receipts);
    }
  }

  void _restore(String id, Json row) {
    // Hosted buffers expose their own mutable JSON snapshots. Do not share
    // those maps with the authoritative receipts kept by the task store.
    final snapshot = _buffer == null
        ? row
        : jsonDecode(jsonEncode(row)) as Json;
    _published[id] = _records[id] = _restoreTaskRow(id, _records[id], snapshot);
  }

  void Function(HostFailure, StackTrace)? onFailure;
  Future<void> flush() async {
    _checkTeamAppend();
    try {
      await _buffer?.flush();
    } catch (e, stack) {
      final failure = HostFailure('tasks', e);
      onFailure?.call(failure, stack);
      Error.throwWithStackTrace(failure, stack);
    }
  }

  Future<void> finish() async {
    if (_buffer == null) {
      close();
    } else {
      try {
        await _buffer.close();
      } catch (e) {
        throw HostFailure('tasks', e);
      }
    }
  }

  void recordBudget(String run, Json row) {
    if (row.keys.any(_ledgerMarkers.contains)) {
      throw const FormatException('Budget payload contains a journal marker');
    }
    final entry = _teamFreeze({...row, 'budgetRun': run}) as Json;
    _validateBudgetRow(entry, first: !_budgetRunsWithRows.contains(run));
    _buffer!.add(entry);
    _budgetRunsWithRows.add(run);
    final rows = budgets.putIfAbsent(run, () => []);
    // Pending claims already consume capacity. Settlements and tree
    // bindings are visible only after commit.
    if (entry['type'] == 'budgetReserved' || entry['carryForward'] == true) {
      rows.add(entry);
    } else {
      afterCommit(() => rows.add(entry));
    }
  }

  int? _lock;
  final _records = <String, TaskRecord>{};
  final _published = <String, TaskRecord>{};
  Iterable<TaskRecord> get published => List.unmodifiable(_published.values);
  TaskRecord? committed(String id) => _published[id];
  void afterCommit(void Function() callback) {
    if (_buffer == null) {
      callback();
    } else {
      _buffer.afterCommit(callback);
    }
  }

  bool indexDirty = false;

  Iterable<TaskRecord> get records => List.unmodifiable(_records.values);

  TaskRecord? lookup(String id) => _records[id];

  TaskRecord? findKey(String owner, String? parent, String key) =>
      _findKey(owner, parent, digest({'key': key}));

  TaskRecord? _findKey(String owner, String? parent, String keyDigest) =>
      _records.values
          .where(
            (record) =>
                record.owner == owner &&
                record.parentTaskId == parent &&
                record._data['idempotencyKey'] == keyDigest,
          )
          .firstOrNull;

  TaskRecord enqueue(
    TaskRequest request, {
    required String owner,
    required String runId,
    required String rootRunId,
    String? parentTaskId,
    required String workspace,
    String? fileRoot,
    required String Function(String) redact,
    bool Function(Object?)? redactScalar,
    required DateTime? deadlineAt,
    String? roleBinding,
    bool teamMember = false,
    String? teamPermissionMode,
    String? workItemReviewerBinding,
    WorkItemWriter? workItemWriter,
    ({String binding, int turn})? subagentSession,
  }) {
    final previous = request.existing(this, owner, parentTaskId);
    if (previous != null) return previous;
    // The target also becomes the executor. Substitution would change
    // the route, so refuse the request before persisting any task record.
    if (redact(request.target) != request.target) {
      throw ToolFailure('protectedTaskTarget');
    }
    // These values control execution. Never substitute a different route,
    // permission mode or timer just to make the evidence safe to store.
    for (final value in [
      workspace,
      fileRoot,
      request.workspaceMode.wire,
      request.requestedPermissionMode,
      teamPermissionMode,
    ].nonNulls) {
      if (redact(value) != value) throw ToolFailure('protectedTaskControl');
    }
    for (final value in [
      request.pollIntervalMs,
      request.deadlineMs,
      request.stallAfterMs,
    ].nonNulls) {
      if (redactScalar?.call(value) == true || redact('$value') != '$value')
        throw ToolFailure('protectedTaskControl');
    }
    final id = newId();
    return _append(id, TaskState.queued, 1, {
      'taskId': id,
      'taskTitle': redact(_safeTaskTitle(request.title)),
      'sessionId': owner,
      'runId': runId,
      'rootRunId': rootRunId,
      if (parentTaskId != null) 'parentTaskId': parentTaskId,
      'workspace': workspace,
      if (fileRoot != null) 'fileRoot': fileRoot,
      'workspaceMode': request.workspaceMode.wire,
      'idempotencyKey': request._keyDigest,
      'requestDigest': request.fingerprint,
      'target': request.target,
      if (roleBinding != null) 'roleBinding': roleBinding,
      if (teamMember) 'teamMember': true,
      if (teamPermissionMode != null) 'permissionMode': teamPermissionMode,
      if (request.workItem case final item?) 'workItem': item.toJson(),
      if (workItemReviewerBinding != null)
        'workItemReviewerBinding': workItemReviewerBinding,
      if (subagentSession != null) ...{
        'subagentSessionId': request.subagentSessionId ?? id,
        'subagentSessionTurn': subagentSession.turn,
        'subagentSessionBinding': subagentSession.binding,
      },
      'pollCount': 0,
      'watch': {
        if (request.pollIntervalMs != null)
          'pollIntervalMs': request.pollIntervalMs,
        if (request.deadlineMs != null) 'deadlineMs': request.deadlineMs,
        if (request.stallAfterMs != null) 'stallAfterMs': request.stallAfterMs,
      },
      if (deadlineAt != null)
        'deadlineAt': deadlineAt.toUtc().toIso8601String(),
    }, workItemWriter);
  }

  TaskRecord transition(
    String id,
    TaskState state, [
    Json data = const {},
    WorkItemWriter? workItemWriter,
  ]) {
    final previous = _records[id]!;
    if (!previous.state.permits(state))
      throw StateError('Invalid task transition');
    return _append(id, state, previous.sequence + 1, {
      ...previous._data,
      ...data,
    }, workItemWriter);
  }

  TaskRecord update(String id, Json data, {WorkItemWriter? workItemWriter}) {
    final previous = _records[id]!;
    return _append(id, previous.state, previous.sequence + 1, {
      ...previous._data,
      ...data,
    }, workItemWriter);
  }

  File _journal(String id) => File(p.join(directory.path, id, 'events.jsonl'));

  TaskRecord _append(
    String id,
    TaskState state,
    int sequence,
    Json data,
    WorkItemWriter? writer,
  ) {
    if (_buffer == null && _lock == null)
      throw StateError('Task store is closed');
    final previous = _records[id];
    final next = TaskRecord._(data, state, sequence);
    if (next.teamMember) _checkTeamAppend();
    final item = next.workItem;
    if ((item != null ||
            previous?.workItem != null ||
            next.teamMember ||
            previous?.teamMember == true ||
            _teamTaskIds.contains(id)) &&
        (writer == null || !identical(writer, _workItemWriter))) {
      throw StateError('Controlled tasks require the orchestrator writer');
    }
    if (!_validWorkItemAppend(previous, next) ||
        !_validTeamTaskAppend(previous, next)) {
      throw StateError('Invalid controlled task update');
    }
    if (previous == null && item != null) {
      validateWorkItemHistory([
        for (final task in _records.values)
          if (task.owner == next.owner && task.workItem?.id == item.id) task,
        next,
      ]);
    }
    final event = <String, dynamic>{
      'schemaVersion': 1,
      'sequence': sequence,
      'time': DateTime.now().toUtc().toIso8601String(),
      'state': state.wire,
      'task': data,
    };
    final encoded = jsonEncode(event);
    final record = TaskRecord.read(jsonDecode(encoded) as Json);
    final file = _buffer == null ? _journal(id) : null;
    if (file == null) {
      _buffer!.add(event);
    } else if (record.teamMember && !_legacyTeamFiles.contains(id)) {
      _appendTeamLine(encoded);
    } else {
      if (sequence == 1) {
        file.parent.createSync();
        file.createSync(exclusive: true);
        restrictPrivateFile(file);
      }
      file.writeAsStringSync('$encoded\n', mode: FileMode.append, flush: true);
    }
    _records[id] = record;
    afterCommit(() => _published[id] = record);
    // A failed projection write must never cause a committed effect to retry.
    if (file != null) _snapshot();
    return record;
  }

  void _snapshot() {
    final file = File(p.join(directory.path, 'index.json'));
    final temp = File('${file.path}.${newId()}.tmp');
    indexDirty = true;
    try {
      temp.createSync(exclusive: true);
      restrictPrivateFile(temp);
      // Only the journal is durable. Readers get an atomic projection and
      // opening the ledger rebuilds it after a crash.
      temp.writeAsStringSync(
        jsonEncode({
          'schemaVersion': 1,
          'tasks': [for (final task in _records.values) task._projection],
        }),
      );
      temp.renameSync(file.path);
      indexDirty = false;
    } on FileSystemException {
      // The next append or open rebuilds the index.
    } finally {
      if (temp.existsSync()) {
        try {
          temp.deleteSync();
        } on FileSystemException {
          // The unique temporary file is never used for recovery.
        }
      }
    }
  }

  void close() {
    if (_lock case final lock?) closeGraphLock(lock);
    _lock = null;
  }
}

/// Read a receipt without owning the writer or repairing an interrupted append.
TaskRecord? readTaskReceipt(File file, String id) {
  TaskRecord? receipt;
  for (final row in readTaskRows(file, repair: false)) {
    receipt = _restoreTaskRow(id, receipt, row);
  }
  if (receipt?.workItem != null) {
    throw ToolFailure('workItemEnvironmentUnavailable');
  }
  return receipt;
}

/// Discard an interrupted final append. Complete rows always end in a newline.
Iterable<Json> readTaskRows(File file, {bool repair = true}) sync* {
  final bytes = file.readAsBytesSync();
  final end = bytes.lastIndexOf(10) + 1;
  if (repair && end != bytes.length) {
    final handle = file.openSync(mode: FileMode.append);
    try {
      handle.truncateSync(end);
      handle.flushSync();
    } finally {
      handle.closeSync();
    }
  }
  for (final line in const LineSplitter().convert(
    utf8.decode(bytes.sublist(0, end)),
  )) {
    yield jsonDecode(line) as Json;
  }
}

Json redactTaskData(
  Json data,
  String Function(String) redact, {
  bool Function(Object?)? scalar,
}) {
  Object? safe(Object? value) => switch (value) {
    final String text => redact(text),
    final List list => list.map(safe).toList(),
    final Json map => {
      for (final entry in map.entries) redact(entry.key): safe(entry.value),
    },
    _ when scalar?.call(value) == true => redactedCredential,
    _ => value,
  };
  return safe(data) as Json;
}
