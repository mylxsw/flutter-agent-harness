import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'runtime.dart';
import 'capability.dart';
import 'policy.dart' show parsePermissionMode, permissionModeRank;
import 'engine.dart' show HarnessEngine;
import 'orchestrator.dart';
import 'tasks.dart'
    show DispatchIdentity, DispatchReceipt, TaskDispatch, WaitingTask;
import 'hooks.dart';
import 'model.dart';
import 'http_transport.dart' show WireClient;
import 'mcp_evidence.dart';
import 'credential_redaction.dart';
import 'questions.dart';
import 'input_channel.dart';
import 'input_policy.dart';
import 'inputs.dart';
import 'budget.dart';
import 'context.dart';
import 'session_repository.dart';
import 'policy_host.dart';
import 'rules.dart';
import 'command.dart';
import 'session.dart';
import 'transcript.dart';
import 'src/task_wait.dart';
import 'src/graph_files.dart' show lockGraphDirectory, closeGraphLock;
import 'workspace.dart';
import 'src/workspace/search.dart' show verifyWorkspaceRoot;
export 'transcript.dart' show GrantRecoveryRequired;
export 'session_repository.dart' show UnknownEffect, WorkspaceEffectConflict;

part 'src/agent_binding.dart';
part 'src/expert_handoff.dart';

Json _attemptModel(PolicyOptions? options) => {
  for (final field in ['connection', 'provider', 'model'])
    if (options?.model[field] case final String value) field: value,
};

class TurnOutcome {
  final String status, turnId;
  final int code;
  final String? answer;
  final bool duplicate;
  TurnOutcome(
    this.turnId,
    this.status,
    this.code, {
    this.answer,
    this.duplicate = false,
  });
}

Map<String, Tool> _sessionTools(
  HarnessPolicy? gate,
  Workspace? workspace,
  Map<String, Tool> tools,
  Set<String> disabled,
  List<Json> Function()? history,
) {
  for (final tool in tools.values) {
    if (tool.workspaceRoot != null && tool.workspaceRoot != workspace?.root) {
      throw ArgumentError('Tool workspace differs from session');
    }
  }
  return {
    ...?gate?.tools,
    if (gate == null && workspace != null) ...workspace.tools(writable: true),
    ...tools,
    if (history != null) ...{
      if (!disabled.contains('ask_user')) 'ask_user': askUser,
      if (!disabled.contains('history_search'))
        'history_search': historySearch(history),
    },
  };
}

// A terminal key is conclusive for one invocation: either return its
// existing task or reject a different request. Neither starts a new child.
final class _TerminalObservation {
  _TerminalObservation(Json receipt, this.original, this.effective)
    : task = receipt['taskId'],
      state = receipt['state'];

  final String task, state;
  final DispatchIdentity original;
  // Earlier journals recorded only the terminal key. Recover the effective
  // request from the subsequent tool event in that case.
  final DispatchIdentity? effective;

  bool covers(DispatchIdentity? request) =>
      request != null &&
      request.owner == original.owner &&
      request.parent == original.parent &&
      request.key == original.key &&
      (effective == null || effective == request);

  void checkResult(DispatchIdentity request, Json result, bool matched) {
    // An interrupted attempt has no task payload. A completed one must
    // agree with both the terminal observation and the actual request.
    if (result.containsKey('taskId')) {
      if (!matched ||
          result['taskId'] != task ||
          result['state'] != state ||
          request != original) {
        throw StateError('Mismatched task replay receipt');
      }
    } else if (result['reason'] == 'taskIdempotencyConflict' &&
        request == original) {
      throw StateError('Unexpected task conflict');
    }
  }
}

DispatchIdentity? _dispatchIdentity(Json row, String owner, String call) {
  if (row['argumentsRedacted'] == true || row['argumentsError'] != null)
    return null;
  try {
    return TaskRequest(
      row['arguments'],
      defaultKey: call,
    ).identity(owner, null);
  } on ToolFailure {
    return null;
  } on TypeError {
    return null;
  }
}

// A task outlives its caller's wait. Keep the origin and request identity
// together: the task ledger can confirm the wait at dispatch, and the same
// terminal receipt in toolFinished can confirm it during offline replay.
final class _TaskReceipts {
  final _origins = <String, ({String run, DispatchIdentity identity})>{};

  void remember(String run, String task, DispatchIdentity identity) {
    final origin = (run: run, identity: identity);
    final previous = _origins.putIfAbsent(task, () => origin);
    // Another turn can wait for the same live task without owning it.
    if (previous.identity != identity)
      throw StateError('Mismatched task origin');
  }

  DispatchIdentity? confirmed(Json result) {
    final origin = _origins[result['taskId']];
    return origin != null &&
            result['rootRunId'] == origin.run &&
            result['runId'] == origin.run &&
            origin.identity.matches(result) &&
            TaskState.values.any((s) => s.terminal && s.wire == result['state'])
        ? origin.identity
        : null;
  }

  Json? terminalProof(TaskRecord? task) {
    if (task == null || !task.state.terminal) return null;
    final data = task.toJson();
    if (confirmed(data) == null) return null;
    return {
      for (final field in const [
        'sessionId',
        'rootRunId',
        'runId',
        'taskId',
        'idempotencyKey',
        'requestDigest',
        'state',
      ])
        field: data[field],
    };
  }

  _TerminalObservation? observation(Json row, String owner) {
    final receipt = row['taskReceipt'];
    final prior = receipt is Json ? confirmed(receipt) : null;
    if (prior == null || prior.owner != owner) return null;
    final data = row['taskInvocation'];
    if (data == null && !row.containsKey('toolCallId')) {
      return _TerminalObservation(receipt, prior, null);
    }
    if (row['toolCallId'] is! String ||
        data is! Json ||
        data['idempotencyKey'] != prior.key ||
        data['requestDigest'] is! String ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(data['requestDigest']) ||
        data['reuse'] != (data['requestDigest'] == prior.fingerprint)) {
      return null;
    }
    return _TerminalObservation(receipt, prior, (
      owner: owner,
      parent: null,
      key: prior.key,
      fingerprint: data['requestDigest'] as String,
    ));
  }

  // Older journals may have no result for the original call, e.g. when
  // its parent cancelled a wait. A later result must match the paused
  // task ID as well as the owner, original run, key and request digest.
  bool finish(String run, DispatchIdentity identity, Json result) {
    if (!result.containsKey('taskId') &&
        result['status'] == 'rejected' &&
        result['reason'] == 'taskIdempotencyConflict') {
      return _origins.values.any(
        (origin) =>
            origin.identity.owner == identity.owner &&
            origin.identity.parent == identity.parent &&
            origin.identity.key == identity.key &&
            origin.identity.fingerprint != identity.fingerprint,
      );
    }
    final task = result['taskId'];
    if (task is! String || !identity.matches(result)) return false;
    final replay = confirmed(result) != null;
    if (result['rootRunId'] == run && result['runId'] == run) {
      remember(run, task, identity);
    }
    return replay;
  }
}

class DurableSession {
  final Directory? _directory;
  Directory get directory =>
      _directory ?? (throw StateError('File session required'));
  final SessionRepository repository;
  final AgentBinding? agent;
  String? _handoffParent;
  BudgetCeiling Function(List<Json>)? _handoffBudget;
  String? _handoffCurrency;

  ({
    String request,
    String input,
    bool resume,
    ExpertLimits limits,
    Cancellation? cancel,
  })?
  _expertAdmission;

  void _verifyScope(List<Json> rows) {
    AgentBinding.verify(rows, agent);
    if (rows.firstOrNull?['handoffParent'] != _handoffParent) {
      throw StateError('Open the logical conversation to use its expert.');
    }
  }

  Future<List<Json>> _authorizedHistory() async {
    final rows = await repository.history();
    _verifyScope(rows);
    return rows;
  }

  Future<Transcript> read() async =>
      Transcript.fold(await _authorizedHistory());

  Future<SessionWriter> _openFile(FileSessionRepository file) async {
    return SessionWriter.open(
      file.directory,
      redact: redactJournal,
      onVerifiedHistory: _verifyScope,
    );
  }

  Future<SessionJournal> _open({bool controlHandoff = false}) async {
    agent?.checkAuthority();
    final SessionJournal writer;
    try {
      writer = switch (repository) {
        FileSessionRepository file => await _openFile(file),
        _ => await repository.open(redact: redactJournal),
      };
    } on SessionBusy {
      await _authorizedHistory();
      rethrow;
    }
    try {
      _verifyScope(writer.rows);
      if (!controlHandoff && _activeExpert(writer.rows) != null) {
        throw StateError('An expert owns this conversation. Return first.');
      }
      return writer;
    } catch (_) {
      await writer.close();
      rethrow;
    }
  }

  /// Archive an idle named session under its exclusive writer lease.
  Future<void> archiveAgent() async {
    if (agent == null || _closing != null || _turnToken != null) {
      throw StateError('Archiving requires an idle named agent session.');
    }
    final writer = await _open();
    try {
      if (Transcript.fold(writer.rows).unresolved.isNotEmpty) {
        throw StateError(
          'Resolve the agent session’s outstanding effects before archiving.',
        );
      }
      writer.record({'type': 'agentArchived'});
    } finally {
      await writer.close();
    }
  }

  /// No file tools or workspace access unless explicitly supplied by the host.
  DurableSession.stored(
    this.repository, {
    this.engine,
    this.redactJournal,
    this.suppliedWorkspace,
    this.agent,
  }) : _directory = null,
       store = null,
       effectDirectory = null,
       offlineInputPolicy = null;
  final HarnessEngine? engine;
  final SessionStore? store;
  final Directory? effectDirectory;
  final Directory? suppliedWorkspace;
  final String Function(String)? redactJournal;
  final InputPolicySource Function()? offlineInputPolicy;
  DurableSession(
    Directory directory, {
    this.engine,
    this.store,
    this.effectDirectory,
    this.suppliedWorkspace,
    this.redactJournal,
    this.offlineInputPolicy,
    this.agent,
  }) : _directory = directory,
       repository = FileSessionRepository(directory);
  final _jobs = CommandJobs();
  final _pendingJobEvents = Queue<Json>();
  Future<void>? _idleJobFlush;
  SessionJournal? _jobWriter;
  Cancellation? _turnToken;
  Completer<void>? _turnEnded;
  Future<void>? _closing;

  void _flushJobEvents(SessionJournal writer) {
    while (_pendingJobEvents.isNotEmpty) {
      writer.record(_pendingJobEvents.first);
      _pendingJobEvents.removeFirst();
    }
  }

  Future<void> _persistIdleJobEvents() async {
    try {
      final writer = await _open();
      try {
        _flushJobEvents(writer);
      } finally {
        await writer.close();
      }
    } on Exception {
      // A concurrent client or an I/O failure can prevent an idle append.
      // Keep the evidence for the next turn or close, where errors surface.
    }
  }

  void _recordJobEvent(
    SessionJournal originWriter,
    ToolContext context,
    String type,
    Json data,
  ) {
    final origin = context.invocation!;
    final writer = _jobWriter;
    if (identical(writer, originWriter)) {
      context.emit(type, data);
      return;
    }
    // The originating Run has finished or paused. Keep its runId and callId,
    // but use the current writer so sequence numbers remain session-wide.
    final event = {
      'type': type,
      'runId': origin.runId,
      'toolCallId': origin.toolCallId,
      'at': DateTime.now().toUtc().toIso8601String(),
      ...data,
    };
    if (writer != null) {
      writer.record(event);
    } else if (type != 'jobProgress') {
      _pendingJobEvents.add(event);
      flushIdleJobEvents();
    }
  }

  /// Retry an idle journal append after a temporary writer or I/O failure.
  void flushIdleJobEvents() {
    if (_closing != null || _jobWriter != null || _pendingJobEvents.isEmpty)
      return;
    _idleJobFlush ??= _persistIdleJobEvents().whenComplete(() {
      _idleJobFlush = null;
    });
  }

  /// Includes job events that still need to be written to the journal.
  bool get hasLiveJobs =>
      _jobs.hasRunningJobs ||
      _idleJobFlush != null ||
      _pendingJobEvents.isNotEmpty;

  /// Stop this host's jobs and persist their final events before closing.
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _turnToken?.cancel();
    await _turnEnded?.future;
    try {
      await _jobs.shutdown();
    } finally {
      await _idleJobFlush;
      if (_pendingJobEvents.isNotEmpty) {
        final writer = await _open();
        try {
          _flushJobEvents(writer);
        } finally {
          await writer.close();
        }
      }
    }
  }

  Iterable<Json> unresolvedEffects(Transcript state) =>
      state.unresolved.where((row) => !_jobs.owns(row['result']?['jobId']));

  AgentParentAuthority? _delegation;

  /// Issue a child grant from this session's live policy and shared budget.
  AgentParentAuthority authorizeChild() {
    final grant = _delegation;
    if (grant == null) {
      throw StateError('A budgeted live parent agent turn is required.');
    }
    grant.check();
    return grant;
  }

  Json Function(Json)? _liveInput;
  String? _startingInputRequest;
  String? Function(String)? _liveCancel;

  /// Cancel the active turn on this instance. File sessions also support
  /// forwarding to another CLI process via the existing control directory.
  Future<String?> cancelAsync(String request) async {
    final writer = _jobWriter;
    final callback = _liveCancel;
    if (writer != null && callback != null) {
      AgentBinding.verify(writer.rows, agent);
      final turn = callback(request);
      if (writer case final BufferedEventLog journal) await journal.flush();
      return turn;
    }
    if (_directory != null) {
      final before = transcript;
      final prior = _cancelledTurn(before.events, request);
      if (prior != null) return prior;
      final target = _forwardCancel(before, request);
      if (target == null) return null;
      final watch = Stopwatch()..start();
      // Scan the committed prefix once, then only newly appended bytes.
      final feed = SessionFeed(directory).lines(
        after: before.events.length,
        follow: true,
        keepFollowing: () {
          if (watch.elapsed > const Duration(seconds: 10)) {
            throw TimeoutException('Cancellation receipt not confirmed');
          }
          return SessionWriter.active(directory);
        },
      );
      await for (final line in feed) {
        final e = jsonDecode(line) as Json;
        agent?.checkAuthority();
        if (e['runId'] != target) continue;
        if (e['type'] == 'cancelRequested' && e['requestId'] == request)
          return target;
        if (_phaseEvents.contains(e['type'])) return null;
      }
      return null;
    }
    return _cancelledTurn(await _authorizedHistory(), request);
  }

  String? _cancelledTurn(List<Json> rows, String request) => rows
      .where(
        (e) =>
            e['type'] == 'cancelRequested' && e['requestId'] == request ||
            e['type'] == 'runFinished' && e['cancelReceipt'] == request,
      )
      .firstOrNull?['runId'];

  /// Queue a follow-up. Protected text may only go to a live receiver.
  Future<Json> queueAsync(String text, {String? requestId}) async {
    final input = <String, dynamic>{
      'kind': 'queue',
      'text': text,
      'requestId': requestId ?? newId(),
    };
    final receive = _liveInput;
    if (receive != null) {
      final writer = _jobWriter!;
      AgentBinding.verify(writer.rows, agent);
      final receipt = receive(input);
      if (writer case final BufferedEventLog journal) await journal.flush();
      return receipt;
    }
    if (input['requestId'] == _startingInputRequest) {
      final writer = _jobWriter!;
      _verifyScope(writer.rows);
      final prior = InputInbox(null).received(writer.rows, input);
      if (prior != null) return prior;
      throw const FormatException('Request id belongs to the starting turn');
    }
    bool protected(String value) =>
        hasInputCredential(value) ||
        (redactJournal != null && redactJournal!(value) != value);
    if (_directory != null) {
      return InputInbox(
        directory,
      ).send(input, requiresLiveReceiver: protected, agent: agent);
    }
    final SessionJournal writer;
    try {
      writer = await _open();
    } on SessionBusy {
      // Another receiver may already be consuming the committed receipt.
      final prior = InputInbox(
        null,
      ).received(await _authorizedHistory(), input);
      if (prior != null) return prior;
      rethrow;
    }
    try {
      final inbox = InputInbox(
        null,
        journal: writer,
        redactText: redactJournal,
      );
      final previous = inbox.received(writer.rows, input);
      if (previous != null) return previous;
      if (protected(text))
        throw const FormatException(
          'Protected input requires an active session receiver',
        );
      return inbox.record(writer, input, null);
    } finally {
      await writer.close();
    }
  }

  Future<Json> discardInput(String inputId, String request) async {
    final writer = await _open();
    try {
      return InputInbox.discardFrom(writer, inputId, request);
    } finally {
      await writer.close();
    }
  }

  final _protectedInputs = <String, String>{};
  final _inputCredentials = <String>{};

  bool hasInputCredential(String text) => _inputCredentials.any(text.contains);

  String redactInputCredentials(String text, Iterable<String> additional) =>
      maskKnownCredentials(text, {..._inputCredentials, ...additional});

  bool hasInputCredentialScalar(Object? value) =>
      matchesCredentialScalar(value, _inputCredentials);

  ({String text, String evidence, String requestId})? get queuedInput =>
      _queued(Session.history(directory).toList());

  Future<({String text, String evidence, String requestId})?>
  queuedInputAsync() async => _queued(await _authorizedHistory());

  ({String text, String evidence, String requestId})? _queued(List<Json> rows) {
    AgentBinding.verify(rows, agent);
    final inbox = InputInbox(_directory, liveText: _protectedInputs);
    final row = inbox.queuedFrom(rows);
    if (row == null) return null;
    return (
      text: inbox.liveText(row),
      evidence: row['text'] as String,
      requestId: row['requestId'] as String,
    );
  }

  /// Deliver local steering without writing its original text to a spool.
  Json steer(String text, {String? requestId}) {
    if (_directory == null)
      throw StateError('Use steerAsync for stored sessions');
    return _steer(text, requestId);
  }

  Future<Json> steerAsync(String text, {String? requestId}) async {
    final writer = _jobWriter;
    final receipt = _steer(text, requestId);
    if (writer case final BufferedEventLog journal) await journal.flush();
    return receipt;
  }

  Json _steer(String text, String? requestId) {
    final receive = _liveInput;
    if (receive == null) throw StateError('No active turn to steer');
    return receive({
      'kind': 'steer',
      'source': InputInbox.terminalSteering,
      'requestId': requestId ?? newId(),
      'interrupt': true,
      'text': text,
    });
  }

  Transcript get transcript {
    final rows = Session.history(directory).toList();
    _verifyScope(rows);
    return Transcript.fold(rows);
  }

  bool _hasFileHistory(Transcript state) {
    if (state.events.any(
      (e) =>
          const {
            'toolProposed',
            'approvalRequested',
            'toolStarted',
            'toolFinished',
          }.contains(e['type']) &&
          requiresLocalFiles(e),
    ))
      return true;
    final next = state.pause?['checkpoint']?['next'];
    return next is Json &&
        [next['calls'], next['remainingCalls']].whereType<List>().any(
          (group) => group.whereType<Json>().any(requiresLocalFiles),
        );
  }

  void _checkBinding(String root) {
    if (redactJournal != null && redactJournal!(root) != root) {
      throw const FormatException('Workspace identity cannot be redacted');
    }
  }

  /// An operator must verify the original coding directory out of band for
  /// sessions created before file roots were recorded. Never runs a tool.
  Future<bool> confirmLegacyWorkspace({
    required String sessionId,
    required String requestId,
  }) async {
    if (_directory != null || suppliedWorkspace == null || requestId.isEmpty)
      throw ArgumentError(
        'Supply the verified legacy workspace and request ID',
      );
    final root = suppliedWorkspace!.resolveSymbolicLinksSync();
    final writer = await _open();
    try {
      final state = Transcript.fold(writer.rows);
      if (writer.sessionId != sessionId || !_hasFileHistory(state))
        throw StateError('Expected the original legacy session');
      if (state.fileRoot != null) {
        if (state.fileRoot != root)
          throw const FormatException('Workspace mismatch');
        return false;
      }
      _checkBinding(root);
      writer.record({
        'type': 'workspaceBound',
        'fileRoot': root,
        'requestId': requestId,
        'legacy': true,
      });
      return true;
    } finally {
      await writer.close();
    }
  }

  String _scope(Transcript state, Workspace? workspace, {Json? grant}) =>
      state.policyWorkspace(suppliedRoot: workspace?.root, grant: grant);

  void _verifyPolicy(
    Transcript state,
    Workspace? workspace,
    PolicyGate? policy,
  ) {
    if (policy is HarnessPolicy &&
        (policy.workspaceId != _scope(state, workspace) ||
            policy.fileRoot != workspace?.root)) {
      throw ArgumentError('Policy workspace differs from session');
    }
  }

  Workspace files(Transcript state) {
    final path = state.workspace,
        supplied = suppliedWorkspace?.resolveSymbolicLinksSync();
    if (_directory == null && supplied != null) {
      final binding = state.fileRoot;
      if (binding != null && supplied != binding ||
          binding == null && _hasFileHistory(state)) {
        throw const FormatException(
          'Workspace differs from recorded file root',
        );
      }
      if (binding == null) _checkBinding(supplied);
      return _openRoot(supplied, state);
    }
    if (path != null && supplied != null && path != supplied)
      throw FormatException('Workspace differs from recorded path');
    if (path == null)
      throw FormatException('Session has no recorded workspace');
    return _openRoot(path, state);
  }

  Workspace _openRoot(String expected, Transcript state) {
    final actual = Workspace(Directory(expected));
    if (actual.root != expected) {
      throw const FormatException('Recorded workspace path changed');
    }
    return actual..restoreObservations(state.events);
  }

  TurnOutcome? duplicate(
    Transcript state,
    String request,
    String task, {
    required bool active,
    List<ImageContent> images = const [],
  }) {
    final run = state.requests[request];
    if (run == null) return null;
    agent?.checkAuthority();
    final identity = run['requestInputSha256'];
    if (identity is String
        ? identity != requestInputDigest(task, images) ||
              (run['images'] is List && (run['images'] as List).isNotEmpty) !=
                  images.isNotEmpty
        : run['message'] != task || images.isNotEmpty)
      throw FormatException('Request id $request was used for different input');
    final id = run['runId'] as String;
    final finish = state.finishes[id];
    final status = finish?['status'] ?? (active ? 'active' : 'interrupted');
    return TurnOutcome(
      id,
      status,
      _code(state, id, status),
      answer: finish?['answer'],
      duplicate: true,
    );
  }

  int _code(Transcript state, String id, String status) {
    if (status == 'paused')
      return state.pause?['reason'] == 'awaitingAnswer' ? 8 : 7;
    if (status == 'active') return 6;
    if (status == 'cancelled') return 3;
    if (status != 'completed') return 1;
    return completedToolExitCode(state.events.where((e) => e['runId'] == id));
  }

  Directory? _effectRoot(Transcript state) {
    if (effectDirectory case final root?) {
      return Directory(root.resolveSymbolicLinksSync());
    }
    if (repository case final FileSessionRepository file) {
      final session = Directory(file.directory.resolveSymbolicLinksSync());
      // Standard SessionStore layout is self-describing, including --session.
      if (p.basename(session.path) == state.events.first['sessionId'])
        return session.parent;
    }
    return store?.directory;
  }

  void guard(Transcript state, Workspace workspace) =>
      _guard(state, workspace.root, {});

  void _guard(Transcript state, String scope, Map<String, int> checked) {
    void check(Iterable<Json> unresolved) {
      final e = unresolved.firstOrNull;
      if (e != null) throw UnknownEffect(e['sessionId'], e['toolCallId']);
    }

    check(unresolvedEffects(state));
    final root = _effectRoot(state);
    if (root == null) return;
    final sessionPath = (repository as FileSessionRepository).directory
        .resolveSymbolicLinksSync();
    for (final dir in _effectJournals(root)) {
      if (p.equals(dir.path, sessionPath)) continue;
      final journal = File(p.join(dir.path, 'events.jsonl'));
      if (!journal.existsSync()) continue;
      // Committed prefixes are append-only. Recheck the length under the
      // root lock, and never cache an unfinished last line as committed.
      if (checked[dir.path] == journal.lengthSync()) continue;
      final header = Session.header(dir);
      if (header?['workspace'] case final String root when root != scope) {
        continue;
      }
      final sibling = Transcript.fold(
        Session.history(dir, onCommittedLength: (n) => checked[dir.path] = n),
      );
      if (sibling.effectWorkspace != scope) continue;
      if ((agent != null || sibling.events.firstOrNull?['agent'] is Json) &&
          sibling.unresolved.isNotEmpty) {
        throw const WorkspaceEffectConflict();
      }
      check(sibling.unresolved);
    }
  }

  static Iterable<Directory> _effectJournals(Directory root) sync* {
    for (final directory
        in root.listSync(followLinks: false).whereType<Directory>()) {
      if (p.basename(directory.path) != 'agent-sessions') {
        yield directory;
        continue;
      }
      // The controller stores named transcripts in revision directories.
      // These directories never own the workspace effect lock.
      for (final scope
          in directory.listSync(followLinks: false).whereType<Directory>()) {
        yield* scope.listSync(followLinks: false).whereType<Directory>();
      }
    }
  }

  // The lock is held only for sibling validation and the synchronous,
  // flushed start record. Never hold it across a tool or host callback.
  void _claimFileEffect(
    Transcript state,
    String scope,
    Map<String, int> checked,
    void Function() append,
  ) {
    final root = _effectRoot(state)!;
    int? lock;
    RandomAccessFile? handle;
    try {
      if (Platform.isMacOS || Platform.isLinux) {
        lock = lockGraphDirectory(root.path);
      } else {
        handle = File(
          p.join(root.path, 'effects.lock'),
        ).openSync(mode: FileMode.append);
        handle.lockSync(FileLock.exclusive);
      }
      _guard(state, scope, checked);
      append();
    } finally {
      if (lock != null) closeGraphLock(lock);
      handle?.closeSync();
    }
  }

  Directory get controls => Directory('${directory.path}/control');
  static const _phaseEvents = {
    'runStarted',
    'runResumed',
    'runPaused',
    'runFinished',
  };
  static int? _activePhase(List<Json> rows, String turn) {
    for (final e in rows.reversed) {
      if (e['runId'] != turn || !_phaseEvents.contains(e['type'])) continue;
      return e['type'] == 'runStarted' || e['type'] == 'runResumed'
          ? e['sequence'] as int
          : null;
    }
    return null;
  }

  String? cancel(String request) {
    final state = transcript;
    return _cancelledTurn(state.events, request) ??
        _forwardCancel(state, request);
  }

  String? _forwardCancel(Transcript state, String request) {
    final turn = state.unfinished.lastOrNull?['runId'] as String?;
    if (turn == null) return null;
    final phase = _activePhase(state.events, turn);
    if (phase == null || !SessionWriter.active(directory)) return null;
    controls.createSync();
    final key = sha256.convert(utf8.encode(request));
    final file = File('${controls.path}/cancel-$turn-$phase-$key.json');
    final tmp = File('${controls.path}/${newId()}.tmp');
    tmp.writeAsStringSync(
      jsonEncode(
        agent == null
            ? request
            : {'request': request, 'agent': agent!.identity},
      ),
      flush: true,
    );
    try {
      if (!file.existsSync()) tmp.renameSync(file.path);
    } finally {
      if (tmp.existsSync()) tmp.deleteSync();
    }
    return turn;
  }

  Future<Json> revokeGrant(String grant, String request) async {
    final event = {
      'type': 'grantRevoked',
      'grantId': grant,
      'requestId': request,
    };
    File? pending;
    while (true) {
      final rows = (await read()).events;
      final existing = rows.where((r) => r['grantId'] == grant).lastOrNull;
      if (existing == null) throw FormatException('Unknown grant');
      if (existing['type'] == 'grantRevoked') return existing;
      try {
        final writer = await _open();
        try {
          final last = writer.rows.where((r) => r['grantId'] == grant).last;
          final result = last['type'] == 'grantRevoked'
              ? last
              : writer.record(event);
          if (pending?.existsSync() == true) pending!.deleteSync();
          return result;
        } finally {
          await writer.close();
        }
      } on SessionBusy {
        if (_directory == null) rethrow;
        if (pending == null) {
          controls.createSync();
          pending = File(p.join(controls.path, 'revoke-${newId()}'));
          final temp = File(p.join(controls.path, newId()));
          temp.writeAsStringSync(jsonEncode(event), flush: true);
          // Once published, only the session writer consumes this file.
          temp.renameSync(pending.path);
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  }

  Future<Json> setBudget(
    String request,
    int? tokens,
    int? cost,
    Json? prices,
  ) async {
    if (tokens == null && cost == null)
      throw FormatException('Supply a session token or cost limit');
    final writer = await _open();
    try {
      final data = {
        'type': 'constraintsDeclared',
        'scope': 'session',
        'requestId': request,
        if (tokens != null) 'tokenBudget': tokens,
        if (cost != null) ...{'costMicros': cost, 'prices': prices},
      };
      final previous = writer.rows
          .where((e) => e['scope'] == 'session' && e['requestId'] == request)
          .lastOrNull;
      if (previous != null) {
        if (data.entries.any(
          (e) => jsonEncode(previous[e.key]) != jsonEncode(e.value),
        ))
          throw FormatException('Request id reused with different limits');
        return previous;
      }
      // Detached children refresh under this same lease at admission.
      // Do not initialize a task engine as a side effect of setting limits.
      return writer.record(data);
    } finally {
      await writer.close();
    }
  }

  // Some old waits saved the pre-hook call. Only use evidence from this
  // exact proposal, after authorization and before the wait was recorded.
  static bool _executionEvidence(Json row) =>
      row['type'] == 'policyEvaluated' &&
      row['name'] == 'task_dispatch' &&
      row['phase'] == 'execution' &&
      row['verdict'] == 'allow';

  static Json _waitingCall(List<Json> rows, String run, Json call, Json wait) {
    // Older resumes could save a modified task_wait beside the original
    // selection. Only restore a previously consistent checkpoint of this
    // invocation with the very same wait (including its wake cursors).
    if (call['name'] == 'task_wait' &&
        !sameTaskWait(wait, call['arguments']) &&
        call['argumentsRedacted'] != true &&
        call['argumentsError'] == null) {
      for (final row in rows.reversed) {
        if (row['runId'] != run ||
            row['type'] != 'runPaused' ||
            row['taskWait']?['toolCallId'] != call['toolCallId'] ||
            digest(row['taskWait']) != digest(wait))
          continue;
        final prior =
            (row['checkpoint']?['next']?['calls'] as List?)?.firstOrNull;
        if (prior is Json &&
            prior['name'] == 'task_wait' &&
            prior['toolCallId'] == call['toolCallId'] &&
            prior['argumentsRedacted'] != true &&
            prior['argumentsError'] == null &&
            sameTaskWait(wait, prior['arguments'])) {
          return {...call, 'arguments': prior['arguments']};
        }
      }
    }
    if (call['name'] != 'task_dispatch' || wait['dispatch'] != null)
      return call;
    for (final row in rows.reversed) {
      if (row['runId'] != run || row['toolCallId'] != call['toolCallId'])
        continue;
      if (row['type'] == 'toolProposed' || row['type'] == 'toolFinished') break;
      if (_executionEvidence(row) ||
          row['type'] == 'taskDispatchRequested' &&
              row.containsKey('arguments')) {
        return {
          ...call,
          'arguments': row['arguments'],
          if (row['argumentsRedacted'] == true) 'argumentsRedacted': true,
        };
      }
    }
    return call;
  }

  // Check ownership before consuming the checkpoint, even when the host
  // enabled task tools. Without those tools only terminal results can resume.
  Json _validateWait(
    String owner,
    Json call,
    Json wait,
    Orchestrator? runtime, {
    required bool readOnly,
  }) {
    Never unavailable() => throw StateError(
      'Reopen the task engine and enable task tools to resume',
    );
    if (!validTaskWait(wait) ||
        call['argumentsRedacted'] == true ||
        call['argumentsError'] != null ||
        (call['name'] == 'task_wait' &&
            (wait.containsKey('dispatch') ||
                !sameTaskWait(wait, call['arguments'])))) {
      unavailable();
    }
    final ids = (wait['taskIds'] as List).cast<String>();
    final results = <Json>[];
    for (final id in ids) {
      if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) unavailable();
      TaskRecord? receipt;
      if (runtime != null) {
        receipt = runtime.tasks.committed(id);
      } else if (store != null) {
        final file = File(
          p.join(store!.directory.path, 'tasks', id, 'events.jsonl'),
        );
        if (file.existsSync()) receipt = readTaskReceipt(file, id);
      }
      if (receipt == null ||
          receipt.id != id ||
          receipt.owner != owner ||
          receipt.parentTaskId != null)
        unavailable();
      if (readOnly && receipt.workItem != null) {
        throw ToolFailure('workItemEnvironmentUnavailable');
      }
      if (readOnly && receipt.subagentSessionId != null) {
        throw ToolFailure('subagentSessionEnvironmentUnavailable');
      }
      if (readOnly && !receipt.state.terminal) unavailable();
      if (call['name'] == 'task_dispatch') {
        final identity = _dispatchIdentity(call, owner, call['toolCallId']);
        if (identity == null ||
            call['arguments']['wait'] != true ||
            !receipt.matchesWait(wait, identity))
          unavailable();
      }
      results.add(receipt.toJson());
    }
    if (call['name'] == 'task_wait') return {'tasks': results};
    if (call['name'] != 'task_dispatch' || ids.length != 1) unavailable();
    return results.single;
  }

  static Set<String> _meteredTrees(List<Json> history, _TaskReceipts receipts) {
    final required = <String>{};
    final metered = <String, bool>{};
    final mirrored = <String>{};
    final treeEnabled = <String, bool>{};
    // The same suspended invocation can continue. For a different call in
    // a newly metered segment, defer the decision until its result proves
    // terminal reuse or a rejected key conflict. Missing evidence fails closed.
    final unmeteredCalls = <(String, String, DispatchIdentity?)>{};
    final unconfirmed = <(String, String)>{};
    final sources = BranchSources(history);
    final verified = <(String, String), _TerminalObservation>{};
    final proposals = <(String, String), DispatchIdentity?>{};
    final current = <String, String>{};
    for (final row in history) {
      final id = row['runId'];
      if (id is! String) continue;
      String owner() => sources.ownerAt(row['sequence'], row['sessionId']);
      switch (row['type']) {
        case 'runStarted' || 'runResumed':
          // A resume can replay a dispatch from an unmetered segment.
          // Its new client has incurred no usage until it reserves.
          if (row['taskMetered'] case final bool enabled) {
            metered[id] ??= enabled;
          }
          treeEnabled[id] = row['taskMetered'] == true;
        case 'policyEvaluated' when _executionEvidence(row):
          final call = row['toolCallId'];
          if (call is String && current[id] == call) {
            proposals[(id, call)] = _dispatchIdentity(row, owner(), call);
          }
        case 'taskTerminalObserved':
          final call = row['toolCallId'] ?? current[id];
          final observation = receipts.observation(row, owner());
          if (call is! String ||
              current[id] != call ||
              verified.containsKey((id, call))) {
            throw StateError('Mismatched task invocation');
          }
          if (observation == null) {
            throw StateError('Missing task reservations');
          }
          verified[(id, call)] = observation;
          if (observation.effective case final request?) {
            proposals[(id, call)] = request;
          }
        case 'taskTreeBound':
          required.add(id);
          metered[id] = true;
        case 'budgetReserved':
          metered[id] = true;
          if (row['taskTree'] == true || treeEnabled[id] == true) {
            mirrored.add(row['reservationId']);
          }
        case 'budgetSettled':
          if (row['recovered'] == true &&
              mirrored.contains(row['reservationId'])) {
            required.add(id);
          }
        case 'modelRequested':
          // Legacy Model callbacks used a request without a provider or
          // attempt ID. ModelClient supplied both. Unknown histories fail closed.
          if (row['provider'] != null || row['attemptId'] != null) {
            metered[id] = true;
          } else {
            metered[id] ??= false;
          }
        case 'toolProposed':
          current.remove(id);
          final call = row['toolCallId'];
          if (call is! String || row['name'] != 'task_dispatch') continue;
          current[id] = call;
          verified.remove((id, call));
          proposals[(id, call)] = _dispatchIdentity(row, owner(), call);
        case 'toolFinished' when row['name'] == 'task_dispatch':
          final call = row['toolCallId'];
          if (call is! String) continue;
          final proof = verified.remove((id, call));
          if (current[id] == call) current.remove(id);
          final result = row['result'];
          var identity = proposals.remove((id, call));
          // prepare(wait: true) can reject a conflicting key without
          // toolStarted. Older journals only expose hook edits at finish.
          if (proof != null &&
              row['recovered'] != true &&
              row['argumentsRedacted'] != true &&
              row.containsKey('arguments')) {
            final actual = _dispatchIdentity(row, owner(), call);
            if (!proof.covers(actual)) {
              throw StateError('Mismatched task dispatch identity');
            }
            identity = actual;
          }
          if (identity == null || result is! Json) continue;
          final matched = receipts.finish(id, identity, result);
          proof?.checkResult(identity, result, matched);
          if (matched) unconfirmed.remove((id, call));
        case 'taskDispatchRequested' || 'toolStarted' || 'runPaused':
          if (row['taskWait'] == null &&
              row['type'] != 'taskDispatchRequested' &&
              row['name'] != 'task_dispatch')
            continue;
          final call = row['toolCallId'] ?? row['taskWait']?['toolCallId'];
          final proof = verified[(id, call)];
          if (proof != null && current[id] != call) {
            throw StateError('Mismatched task invocation');
          }
          // A masked payload cannot reconstruct the digest. Only a bound
          // observation for this invocation can supply it in that case.
          if (call is String && row.containsKey('arguments')) {
            proposals[(id, call)] = row['argumentsRedacted'] == true
                ? proof?.effective
                : _dispatchIdentity(row, owner(), call);
          }
          final identity = proposals[(id, call)];
          if (proof != null &&
              !proof.covers(identity) &&
              (proof.effective != null || row.containsKey('arguments'))) {
            throw StateError('Mismatched task dispatch identity');
          }
          final switching = metered[id] == false && treeEnabled[id] == true;
          final wait = row['taskWait'];
          if (!switching && identity != null && wait is Json) {
            if (wait['taskIds'] case [final String task]) {
              receipts.remember(id, task, identity);
            }
          }
          if (call is! String || metered[id] != false) {
            required.add(id);
          } else if (switching) {
            if (proof?.covers(identity) == true) {
              unconfirmed.remove((id, call));
            } else if (!unmeteredCalls.contains((id, call, identity))) {
              unconfirmed.add((id, call));
            }
          } else if (wait != null) {
            unmeteredCalls.add((id, call, identity));
          }
      }
    }
    required.addAll(unconfirmed.map((call) => call.$1));
    return required;
  }

  Directory? _taskBudgetDirectory(Orchestrator? accounting) {
    if (accounting != null) {
      return !accounting.tasks.hosted ? accounting.tasks.directory : null;
    }
    final sessionStore = store;
    return sessionStore == null
        ? null
        : Directory(p.join(sessionStore.directory.path, 'tasks'));
  }

  static int? _lockStandaloneTaskBudget(
    Directory? directory,
    Orchestrator? accounting,
  ) {
    if (accounting != null ||
        directory == null ||
        !(Platform.isMacOS || Platform.isLinux)) {
      return null;
    }
    // Fence independent task writers while admitting and settling parent work.
    directory.createSync(recursive: true);
    return lockGraphDirectory(directory.path);
  }

  static List<Json>? _taskBudgetEntries(
    Directory? directory,
    Orchestrator? accounting,
    String id,
  ) {
    if (directory == null) return accounting?.tasks.budgets[id];
    final file = File(p.join(directory.path, 'budgets', '$id.jsonl'));
    return file.existsSync()
        ? readTaskRows(file, repair: false).toList()
        : null;
  }

  static bool _hasTaskBudget(List<Json>? entries) =>
      entries?.any(
        (row) =>
            row['type'] == 'budgetReserved' || row['type'] == 'taskTreeOpened',
      ) ??
      false;

  static BudgetCeiling _remaining(
    Directory? directory,
    Orchestrator? runtime,
    List<Json> history,
    Json? caps,
  ) {
    if (caps == null) return (tokens: null, costMicros: null);
    final used = Orchestrator.sessionUsage(
      directory,
      history,
      budgets: runtime?.tasks.hosted != true ? null : runtime!.tasks.budgets,
    );
    final tokenCap = caps['tokenBudget'] as int?;
    final costCap = caps['costMicros'] as int?;
    return (
      tokens: tokenCap == null ? null : tokenCap - used.tokens,
      costMicros: costCap == null ? null : costCap - used.costMicros,
    );
  }

  Future<Json> inspectContext(
    int window,
    int reserve,
    PolicyOptions? options, {
    Map<String, Tool> tools = const {},
    PolicyGate? hostPolicy,
    Set<String> disabled = const {},
    bool compact = false,
    bool dryRun = false,
    num? compactionRatio,
    ModelClient? summarizer,
  }) async {
    final writer = compact && !dryRun ? await _open() : null;
    final parent = agent?.parentAuthority;
    final token = Cancellation();
    void Function()? releaseParent;
    try {
      if (parent != null && writer != null && summarizer != null) {
        releaseParent = parent._retain(token);
      }
      final state = writer == null
          ? await read()
          : Transcript.fold(writer.rows);
      final planningEvents = [...state.events];
      if (options != null && hostPolicy != null)
        throw ArgumentError('Supply one policy');
      if (agent case final binding?) binding.verifyClient(summarizer);
      if (agent != null && (options?.agent != agent || hostPolicy != null)) {
        throw ArgumentError('Wrong agent policy scope');
      }
      final workspace = _directory != null || suppliedWorkspace != null
          ? files(state)
          : null;
      _verifyPolicy(state, workspace, hostPolicy);
      if (hostPolicy is HarnessPolicy) await hostPolicy.initialize();
      final gate = options == null
          ? null
          : _directory == null
          ? HarnessPolicy.hosted(
              options,
              _scope(state, workspace),
              files: workspace,
              sessionScope: state.events.first['sessionId'],
              history: state.events,
            )
          : createPolicy(
              options,
              workspace!,
              store?.directory,
              directory,
              state.events,
              (_) {},
            );
      await gate?.refresh('', const {});
      final policy = hostPolicy ?? gate;
      final registry = _sessionTools(
        gate,
        workspace,
        tools,
        disabled,
        () => state.events,
      );
      if (agent case final binding?) {
        registry.removeWhere((name, tool) => !binding.allowsTool(name, tool));
      }
      if (policy case final ConnectedToolRegistry connected
          when registry.containsKey('mcp_invoke') ||
              registry.containsKey('capability_discover')) {
        registry.removeWhere((_, tool) => tool is ConnectedTool);
        for (final entry in (await connected.connectedTools()).entries) {
          registry.putIfAbsent(entry.key, () => entry.value);
        }
      }
      final schemas = modelSchemas(registry, policy?.role);
      Json? latest;
      Json? latestOutcome;
      final caps = agent == null
          ? null
          : state.events.lastWhere(
              (row) =>
                  row['type'] == 'constraintsDeclared' &&
                  row['scope'] == 'session',
              orElse: () => const {},
            );
      final limits = caps?.isEmpty == true ? null : caps;
      final planner = ContextPlanner(
        window,
        reserve,
        () => planningEvents,
        (type, data) {
          if (type == 'compactionCommitted') latest = data;
          if (type == 'compactionSkipped' || type == 'contextReduced') {
            latestOutcome = {'type': type, ...data};
          }
          final event = {
            'type': type,
            ...data,
            'standalone': true,
            if (state.starts.isNotEmpty) 'runId': state.starts.keys.last,
          };
          planningEvents.add(event);
          writer?.record(event);
        },
        dryRun ? null : summarizer,
        checkAuthority: agent?.checkAuthority,
        deadline: parent?._deadline,
        ledger:
            writer == null ||
                summarizer == null ||
                limits == null && releaseParent == null
            ? null
            : BudgetLedger(
                'inspect:${writer.sessionId}',
                null,
                (type, data) => writer.record({'type': type, ...data}),
                const [],
                prices:
                    options?.model['prices'] as Json? ??
                    limits?['prices'] as Json?,
                independentPrices: parent != null,
                shared: parent?._ledger,
                parentScope: limits == null
                    ? null
                    : 'session:${writer.sessionId}',
                sessionRemaining: limits == null
                    ? null
                    : () => _remaining(
                        _taskBudgetDirectory(engine?.orchestrator),
                        engine?.orchestrator,
                        writer.rows,
                        limits,
                      ),
              ),
        commit: parent == null && writer is! BufferedEventLog
            ? null
            : () async {
                await parent?._flush();
                if (writer is BufferedEventLog)
                  await (writer as BufferedEventLog).flush();
              },
        modelIdentity: _attemptModel(options),
        compactionRatio: compactionRatio?.toDouble() ?? 0.8,
      );
      final original = state.modelHistory();
      Future<List<Json>> inspectCurrent() => planner.prepare(
        original,
        schemas,
        token,
        inspect: true,
        protectEvidence: (document) => protectMcpCompaction(
          document,
          registry['mcp_invoke']?.credentialValues?.call() ?? const [],
          redact: redactJournal,
        ),
      );
      List<Json> inspected;
      try {
        inspected = await inspectCurrent();
      } on ContextOverflow {
        inspected = original;
      }
      final before = planner.calibratedSize(inspected, schemas);
      late List<Json> history;
      String? blocked;
      try {
        history = await planner.prepare(
          original,
          schemas,
          token,
          force: compact,
          inspect: !compact,
          protectEvidence: (document) => protectMcpCompaction(
            document,
            registry['mcp_invoke']?.credentialValues?.call() ?? const [],
            redact: redactJournal,
          ),
        );
      } on ContextOverflow {
        try {
          history = await inspectCurrent();
        } on ContextOverflow {
          history = original;
        }
        blocked = 'contextOverflow';
      } on CompactionBudget catch (e) {
        try {
          history = await inspectCurrent();
        } on ContextOverflow {
          history = original;
        }
        blocked = e.reason;
      }
      final total = planner.calibratedSize(history, schemas),
          usable = window - (window / 10).ceil() - reserve;
      final compacted = latest != null;
      final skipped = latestOutcome?['type'] == 'compactionSkipped';
      final elided = latestOutcome?['type'] == 'contextReduced';
      final action =
          blocked ??
          (compact && compacted
              ? 'compacted'
              : compact && skipped
              ? 'skipped'
              : compact && elided
              ? 'elided'
              : total > usable
              ? 'reduce'
              : 'send');
      return {
        'estimate': {
          'method': 'heuristic',
          'total': total,
          'window': window,
          'outputReserve': reserve,
          'usable': usable,
        },
        'units': history.length,
        'before': before,
        'after': total,
        'threshold': planner.automaticThreshold,
        'action': action,
        if (blocked != null)
          'reason': blocked
        else if (skipped)
          'reason': latestOutcome?['reason'] ?? 'compactionSkipped'
        else if (elided)
          'reason': 'toolResultsElided',
        'latestCompaction':
            latest?['compactionId'] ??
            state.effectiveEvents
                .where((e) => e['type'] == 'compactionCommitted')
                .lastOrNull?['compactionId'],
      };
    } finally {
      try {
        await writer?.close();
      } finally {
        releaseParent?.call();
      }
    }
  }

  // The answering client and active writer can both clean up this receipt's
  // mailbox file. A successful removal by either process is sufficient.
  void _removeAnswerRequest(File file) {
    try {
      file.deleteSync();
    } on PathNotFoundException {
      // The other process already removed it.
    }
  }

  Future<Json> answer(
    String questionId,
    String request, {
    String? choice,
    String? text,
    bool decline = false,
  }) async {
    SessionJournal writer;
    try {
      writer = await _open();
    } on SessionBusy {
      if (_directory == null) rethrow;
      final q = questions(
        transcript.events,
      ).where((e) => e['questionId'] == questionId).firstOrNull;
      if (q == null || q['status'] != 'pending')
        throw StateError('Question is closed');
      controls.createSync();
      final tmp = File(p.join(controls.path, newId()));
      tmp.writeAsStringSync(
        jsonEncode({
          'requestId': request,
          'questionId': questionId,
          'choice': choice,
          'text': text,
          'decline': decline,
        }),
        flush: true,
      );
      final file = tmp.renameSync(
        p.join(controls.path, 'answer-${newId()}.json'),
      );
      final watch = Stopwatch()..start();
      try {
        while (watch.elapsed < const Duration(seconds: 10)) {
          // The writer flushes its receipt before removing the mailbox file.
          // Observe its state first so a concurrent commit cannot look rejected.
          final pending = file.existsSync();
          final active = SessionWriter.active(directory);
          final event = transcript.events
              .where(
                (e) =>
                    e['questionId'] == questionId &&
                    e['type'] == 'questionAnswered',
              )
              .lastOrNull;
          if (event != null) {
            if (event['requestId'] == request) return event;
            throw StateError('Already answered');
          }
          if (!pending) throw StateError('Answer was rejected');
          if (!active) break;
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      } finally {
        _removeAnswerRequest(file);
      }
      throw SessionBusy();
    }
    try {
      return _answer(
        writer,
        questionId,
        request,
        choice: choice,
        text: text,
        decline: decline,
      );
    } finally {
      await writer.close();
    }
  }

  Json _answer(
    SessionJournal writer,
    String questionId,
    String request, {
    String? choice,
    String? text,
    bool decline = false,
    String client = 'cli',
  }) {
    final rows = writer.rows;
    final question = questions(
      rows,
    ).where((q) => q['questionId'] == questionId).single;
    final choices = choice?.split(',');
    final responder = {'kind': 'user', 'client': client};
    final result = {
      'status': decline ? 'declined' : 'answered',
      'responder': responder,
      if (choices != null) 'choiceIds': choices,
      if (text != null) 'text': text,
    };
    final duplicate = rows
        .where(
          (r) => r['type'] == 'questionAnswered' && r['requestId'] == request,
        )
        .lastOrNull;
    if (duplicate != null &&
        duplicate['questionId'] == questionId &&
        jsonEncode(duplicate['answer']) == jsonEncode(result))
      return duplicate;
    if (duplicate != null) throw FormatException('Request id already used');
    if (question['status'] == 'expired' &&
        !rows.any(
          (r) => r['type'] == 'questionClosed' && r['questionId'] == questionId,
        ))
      writer.record({
        'type': 'questionClosed',
        'runId': question['runId'],
        'questionId': questionId,
        'reason': 'expired',
      });
    if (question['status'] != 'pending')
      throw StateError('Question is ${question['status']}');
    if ([choice != null, text != null, decline].where((b) => b).length != 1)
      throw FormatException('Choose one answer format');
    final ids = (question['options'] as List? ?? [])
        .map((o) => o['id'])
        .toSet();
    if (choices != null &&
        (choices.any((id) => !ids.contains(id)) ||
            choices.length > 1 && question['multiSelect'] != true))
      throw FormatException('Invalid choice');
    if (text != null &&
        (!(question['allowFreeText'] ?? ids.isEmpty) || text.trim().isEmpty))
      throw FormatException('Free text unavailable');
    return writer.record({
      'type': 'questionAnswered',
      'runId': question['runId'],
      'requestId': request,
      'questionId': questionId,
      'answer': result,
      'responder': responder,
    });
  }

  Future<List<Json>> _grantHistory(
    SessionJournal writer,
    PolicyOptions? options, {
    required Iterable<Json> intents,
    String? expectedSource,
  }) async {
    final state = Transcript.fold(writer.rows);
    final scopes = {
      for (final intent in intents) _scope(state, null, grant: intent),
    };
    if (scopes.length != 1) throw const GrantRecoveryRequired();
    final workspace = scopes.single;
    final stored = options?.storedRules;
    final home =
        options?.policyHome ??
        (store == null
            ? null
            : Directory(p.join(store!.directory.path, 'policy')));
    final file = stored != null || home == null
        ? null
        : RuleStore(home, workspace);
    if (stored != null && stored.workspaceId != workspace)
      throw const GrantRecoveryRequired();
    if (stored == null && file == null) throw const GrantRecoveryRequired();
    if (expectedSource != null) {
      final source = stored != null ? await stored.identity() : file!.identity;
      if (source != expectedSource) throw const GrantRecoveryRequired();
    }
    return stored != null
        ? await stored.history()
        : file!.history(receipts: true);
  }

  /// Reject an unbound approval written by an intermediate development build.
  /// The operator must supply the original policy and the reviewed rule ID
  /// (null only after confirming no receipt exists). Never grants or executes.
  Future<bool> rejectLegacyGrant(
    String operationId, {
    required PolicyOptions policy,
    required String? reviewedRuleId,
  }) async {
    final writer = await _open();
    try {
      final intent = Transcript.pendingGrants(writer.rows)[operationId];
      if (intent == null) {
        _clearObsoleteApprovalPause(writer);
        return false;
      }
      if (intent.containsKey('ruleSource') ||
          intent.containsKey('grantFingerprint')) {
        throw StateError('Use recover for a bound approval');
      }
      final rows = await _grantHistory(writer, policy, intents: [intent]);
      final receipts = rows.where((row) => row['requestId'] == operationId);
      if (receipts.length > 1 ||
          receipts.firstOrNull?['ruleId'] != reviewedRuleId) {
        throw const FormatException('Review the original rule receipt');
      }
      if (reviewedRuleId != null &&
          !rows.any(
            (row) =>
                row['ruleId'] == reviewedRuleId && row['type'] == 'ruleRevoked',
          )) {
        throw StateError(
          'Revoke the reviewed rule before rejecting this approval',
        );
      }
      writer.record({
        'type': 'approvalDecided',
        for (final key in ['operationId', 'toolCallId', 'runId', 'name'])
          key: intent[key],
        'approved': false,
        'recovered': true,
        'reason': 'legacyGrantRejected',
        'grantWorkspace': Transcript.fold(
          writer.rows,
        ).policyWorkspace(grant: intent),
        if (reviewedRuleId != null) 'revokedRuleId': reviewedRuleId,
      });
      _clearObsoleteApprovalPause(writer);
      return true;
    } finally {
      await writer.close();
    }
  }

  // A file writer can crash between the decision and the runResumed row.
  // Derive this repair from the committed suffix even with no pending grant.
  void _clearObsoleteApprovalPause(SessionJournal writer) {
    final decisions = <(String, String)>{};
    final rejected = <(String, String)>{};
    final finished = <(String, String)>{};
    for (final row in writer.rows.reversed) {
      switch (row['type']) {
        case 'approvalDecided'
            when row['operationId'] is String && row['recovered'] == true:
          final key = (row['runId'] as String, row['toolCallId'] as String);
          decisions.add(key);
          if (row['approved'] == false &&
              row['reason'] == 'legacyGrantRejected')
            rejected.add(key);
        case 'toolFinished':
          finished.add((row['runId'], row['toolCallId']));
        case 'runPaused':
          // Grant reconciliation must never supersede a cancellation with a
          // smaller pending checkpoint, even after a partial file repair.
          if (decisions.isNotEmpty &&
              _pausedCancellation(writer.rows, row) != null) {
            _recoverCancellation(writer, null);
            return;
          }
          if (rejected.isNotEmpty &&
              _removeRejectedCalls(writer, row, rejected, finished))
            return;
          final ids = row['checkpoint']?['next']?['toolCallIds'] as List?;
          if (row['reason'] == 'awaitingApproval' &&
              ids != null &&
              ids.any((id) => decisions.contains((row['runId'], id)))) {
            writer.record({
              'type': 'runResumed',
              'runId': row['runId'],
              'recovered': true,
            });
          }
          return;
        case 'runResumed' || 'runStarted' || 'runFinished':
          return;
      }
    }
  }

  // Repair from the last pause without opening a gap between removing a
  // rejected call and saving its siblings. A replacement pause supersedes
  // the old one and retains its constraints and task metadata.
  bool _removeRejectedCalls(
    SessionJournal writer,
    Json pause,
    Set<(String, String)> rejected,
    Set<(String, String)> finished,
  ) {
    final next = pause['checkpoint']['next'] as Json;
    final field = next['kind'] == 'question' ? 'remainingCalls' : 'calls';
    final calls = (next[field] as List?)?.cast<Json>() ?? const <Json>[];
    final remaining = <Json>[];
    final run = pause['runId'] as String;
    for (final call in calls) {
      final key = (run, call['toolCallId'] as String);
      if (!rejected.contains(key)) {
        remaining.add(call);
      } else if (finished.add(key)) {
        writer.record({
          ...call,
          'runId': run,
          'type': 'toolFinished',
          'result': {
            'status': 'denied',
            'reason': 'legacyGrantRejected',
            'executed': false,
          },
          'recovered': true,
        });
      }
    }
    if (remaining.length == calls.length) return false;
    if (remaining.isEmpty && next['kind'] != 'question') {
      writer.record({'type': 'runResumed', 'runId': run, 'recovered': true});
    } else {
      writer.record({
        ...pause,
        'recovered': true,
        'checkpoint': {
          ...pause['checkpoint'] as Json,
          'next': {
            ...next,
            field: remaining,
            'toolCallIds': [for (final call in remaining) call['toolCallId']],
          },
        },
      });
    }
    return true;
  }

  // Reconcile an acknowledgement lost after a workspace grant committed.
  // Never re-issue a grant on recovery, even if it has since been revoked.
  Future<void> _reconcileGrants(
    SessionJournal writer,
    PolicyOptions? options,
  ) async {
    final pending = Transcript.pendingGrants(writer.rows);
    if (pending.isEmpty) {
      _clearObsoleteApprovalPause(writer);
      return;
    }
    final source = pending.values.first['ruleSource'];
    for (final entry in pending.entries) {
      final intent = entry.value;
      if (intent['ruleSource'] is! String ||
          intent['grantFingerprint'] is! String) {
        throw GrantRecoveryRequired(unboundOperation: entry.key);
      }
      if (intent['ruleSource'] != source) throw const GrantRecoveryRequired();
    }
    final rows = await _grantHistory(
      writer,
      options,
      intents: pending.values,
      expectedSource: source,
    );
    // Validate all bindings before modifying any recovery state.
    final receipts = {
      for (final entry in pending.entries)
        entry.key: RuleStore.verifyGrant(rows, entry.value),
    };
    final history = Transcript.fold(writer.rows);
    for (final entry in pending.entries) {
      final intent = entry.value;
      final ruleId = receipts[entry.key];
      final committed = ruleId != null;
      writer.record({
        'type': committed ? 'approvalDecided' : 'workspaceGrantAborted',
        for (final field in [
          'operationId',
          'runId',
          'toolCallId',
          'name',
          'arguments',
        ])
          if (intent.containsKey(field)) field: intent[field],
        'grantWorkspace': history.policyWorkspace(grant: intent),
        if (committed) ...{
          'approved': true,
          'grant': 'workspace',
          'ruleId': ruleId,
        },
        'recovered': true,
      });
    }
    _clearObsoleteApprovalPause(writer);
  }

  /// Records recovery for turns a crash left open, as the next submit
  /// would. A turn stopped at an unanswered approval becomes a pause with
  /// reason `awaitingApproval`; resuming it proposes the call again and
  /// asks for a fresh decision. Returns false when there was nothing to
  /// recover, another process holds the session, or an effect is
  /// unresolved. With [externalResumeOnly], recover only a journaled
  /// automatic external continuation and record an intervention for unresolved effects.
  Future<bool> recover({
    void Function(Json)? onInputStatus,
    bool externalResumeOnly = false,
    PolicyOptions? policy,
  }) async {
    await _idleJobFlush;
    if (_directory != null && SessionWriter.active(directory)) return false;
    final SessionJournal writer;
    try {
      writer = await _open();
    } on SessionBusy {
      return false;
    }
    try {
      _flushJobEvents(writer);
      final before = writer.length;
      await _reconcileGrants(writer, policy);
      final state = _recoverCancellation(writer, onInputStatus);
      final resume = state.interruptedExternalResume;
      if (externalResumeOnly && resume == null) return false;
      if (unresolvedEffects(state).isNotEmpty) {
        if (!externalResumeOnly ||
            resume == null ||
            state.externalResumeIntervention != null)
          return false;
        writer.record({
          'type': 'externalResumeIntervention',
          'runId': resume['runId'],
          'requestId': resume['requestId'],
          'reason': 'externalResumeUnresolvedEffects',
          'interventionRequired': true,
        });
        return true;
      }
      final inbox = InputInbox(
        _directory,
        journal: writer,
        onStatus: onInputStatus,
        liveText: _protectedInputs,
      );
      inbox.discardUnavailableFollowUps(writer);
      for (final interrupted in state.interrupted) {
        inbox.discardForTurn(writer, interrupted['runId'], 'interrupted');
      }
      for (final event in state.recoveryRecords()) writer.record(event);
      return writer.length != before;
    } finally {
      await writer.close();
    }
  }

  Future<String?> cancelPaused(
    String request, {
    void Function(Json)? onInputStatus,
  }) async {
    final SessionJournal writer;
    try {
      writer = await _open();
    } on SessionBusy {
      final prior = _cancelledTurn(await _authorizedHistory(), request);
      if (prior != null) return prior;
      rethrow;
    }
    try {
      final transcript = Transcript.fold(writer.rows);
      final pause = transcript.pause;
      final prior = _cancelledTurn(transcript.events, request);
      if (pause == null || (prior != null && prior != pause['runId'])) {
        return prior;
      }
      final intent = _pausedCancellation(transcript.events, pause);
      if (prior != null && intent == null) return prior;
      if (intent == null) {
        writer.record({
          'type': 'cancelRequested',
          'runId': pause['runId'],
          'turnId': pause['runId'],
          'requestId': request,
        });
      }
      _finishCancellation(
        writer,
        transcript,
        pause,
        intent?['requestId'] ?? request,
        onInputStatus,
        receipt: request,
      );
      return pause['runId'];
    } finally {
      await writer.close();
    }
  }

  // A replacement pause repairs the same checkpoint. Only starting or
  // resuming a run establishes a new cancellation boundary.
  Json? _pausedCancellation(List<Json> rows, Json pause) => rows.reversed
      .takeWhile(
        (row) => !const {
          'runStarted',
          'runResumed',
          'runFinished',
        }.contains(row['type']),
      )
      .where(
        (row) =>
            row['type'] == 'cancelRequested' && row['runId'] == pause['runId'],
      )
      .lastOrNull;

  // A file journal commits each row separately. Once the intent is durable,
  // close this checkpoint under the writer lease before considering a resume.
  Transcript _recoverCancellation(
    SessionJournal writer,
    void Function(Json)? onInputStatus,
  ) {
    final state = Transcript.fold(writer.rows);
    final pause = state.pause;
    if (pause == null) return state;
    final intent = _pausedCancellation(state.events, pause);
    if (intent == null) return state;
    _finishCancellation(
      writer,
      state,
      pause,
      intent['requestId'],
      onInputStatus,
    );
    return Transcript.fold(writer.rows);
  }

  void _finishCancellation(
    SessionJournal writer,
    Transcript transcript,
    Json pause,
    String request,
    void Function(Json)? onInputStatus, {
    String? receipt,
  }) {
    final turn = pause['runId'], next = pause['checkpoint']['next'];
    if (next['kind'] == 'question') {
      final id = next['questionId'];
      final call = transcript.calls[next['toolCallId']]!;
      final outcome = questions(
        transcript.events,
      ).singleWhere((e) => e['questionId'] == id);
      if ((outcome['status'] == 'pending' || outcome['status'] == 'expired') &&
          !transcript.events.any(
            (e) => e['type'] == 'questionClosed' && e['questionId'] == id,
          ))
        writer.record({
          'type': 'questionClosed',
          'reason': outcome['status'] == 'expired' ? 'expired' : 'cancelled',
          'runId': turn,
          'questionId': id,
        });
      if (!['toolFinished', 'toolReconciled'].contains(call['type']))
        writer.record({
          ...call,
          'type': 'toolFinished',
          'result':
              outcome['answer'] ??
              {
                'status': outcome['status'] == 'expired'
                    ? 'expired'
                    : 'cancelled',
              },
        });
    }
    // Cancellation terminates the pending calls. Keep an uncertain
    // side effect unresolved and let replay fall back to text in that case.
    for (final call
        in ((next['calls'] ?? next['remainingCalls']) as List? ?? const [])
            .cast<Json>()) {
      final last = transcript.calls[call['toolCallId']];
      if (last != null &&
          (last['type'] == 'toolStarted' && isEffect(last) ||
              ['toolFinished', 'toolReconciled'].contains(last['type'])))
        continue;
      writer.record({
        ...call,
        'type': 'toolFinished',
        'runId': turn,
        'result': {'status': 'cancelled'},
      });
    }
    InputInbox(
      _directory,
      journal: writer,
      onStatus: onInputStatus,
    ).discardForTurn(writer, turn, 'cancelled');
    writer.record({
      'type': 'runFinished',
      'status': 'cancelled',
      'runId': turn,
      'requestId': request,
      if (receipt != null && receipt != request) 'cancelReceipt': receipt,
    });
  }

  Future<T> _editReply<T>(
    int expectedSequence,
    FutureOr<T> Function(SessionJournal, Transcript) edit, {
    Cancellation? cancel,
    void Function()? releaseTaskBudget,
  }) async {
    if (_closing != null) throw StateError('Session is closed');
    final writer = await _open();
    Completer<void>? ended;
    try {
      if (_closing != null) throw StateError('Session is closed');
      ended = _turnEnded = Completer<void>();
      _turnToken = cancel;
      final state = Transcript.fold(writer.rows);
      if (state.sequence != expectedSequence) {
        throw StateError('Session sequence has changed');
      }
      if (hasLiveJobs ||
          (engine?.hasLiveTasks(writer.sessionId) ?? false) ||
          state.unfinished.isNotEmpty ||
          state.pause != null ||
          state.unresolved.isNotEmpty ||
          state.jobs.values.any((job) => job['type'] == 'jobSpawned') ||
          InputInbox.hasPendingFollowUps(writer.rows) ||
          Transcript.pendingGrants(state.events).isNotEmpty ||
          questions(state.events).any((q) => q['status'] == 'pending')) {
        throw StateError('Session has active or unresolved work');
      }
      return await edit(writer, state);
    } finally {
      try {
        await writer.close();
      } finally {
        releaseTaskBudget?.call();
        if (ended != null) {
          _turnToken = null;
          _turnEnded = null;
          ended.complete();
        }
      }
    }
  }

  TranscriptTurn _completedReply(Transcript state, String runId) {
    final turn = state.visibleTurns.where((t) => t.runId == runId).firstOrNull;
    if (state.finishes[runId]?['status'] != 'completed' ||
        turn == null ||
        turn.answer == null) {
      throw StateError('Turn has no visible completed reply');
    }
    return turn;
  }

  /// Hide the completed assistant reply and return its undo operation ID.
  /// The user message stays in both visible history and model context.
  Future<String> deleteTurn({
    required String runId,
    required int expectedSequence,
  }) => _editReply(expectedSequence, (writer, state) {
    _completedReply(state, runId);
    final operationId = newId();
    writer.record({
      'type': 'replyDeleted',
      'runId': runId,
      'operationId': operationId,
    });
    return operationId;
  });

  /// Restore the reply hidden by this active deletion at its original position.
  Future<void> undoDelete({
    required String operationId,
    required int expectedSequence,
  }) => _editReply(expectedSequence, (writer, state) {
    final target = state.visibleTurns
        .where((t) => t.deleteOperationId == operationId)
        .firstOrNull;
    if (target == null) throw StateError('No active deletion for operation ID');
    writer.record({
      'type': 'replyRestored',
      'runId': target.runId,
      'operationId': operationId,
    });
  });

  TranscriptTurn _regenerableReply(Transcript state, String runId) {
    final turn = _completedReply(state, runId);
    if (turn.images.isNotEmpty ||
        state.events.any(
          (e) =>
              e['runId'] == runId &&
              (e['type'] == 'inputApplied' ||
                  e['type'] == 'toolProposed' ||
                  e['type'] == 'modelResponded' && e['kind'] == 'call'),
        )) {
      throw StateError('Regeneration requires a plain-text exchange');
    }
    final start = state.starts[runId]!;
    final digest = requestInputDigest(turn.userMessage, const []);
    final receipt = start['inputId'] == null
        ? null
        : state.events
              .where(
                (row) =>
                    row['type'] == 'inputReceived' &&
                    row['inputId'] == start['inputId'],
              )
              .firstOrNull;
    if (start.containsKey('requestInputSha256') &&
            start['requestInputSha256'] != digest ||
        receipt != null &&
            receipt.containsKey('inputTextSha256') &&
            receipt['inputTextSha256'] != digest) {
      throw StateError('Original message is unavailable for regeneration');
    }
    return turn;
  }

  /// Replace a completed plain-text reply using the host's selected client.
  /// Throws [ModelError] on cancellation, budget refusal or provider failure.
  Future<void> regenerate({
    required String runId,
    required int expectedSequence,
    required ModelClient client,
    required Cancellation cancel,
    String? model,
    int outputReserve = 8192,
    Json? prices,
  }) {
    if (agent != null)
      throw StateError('Send a new turn to revise an agent reply.');
    int? standaloneBudgetLock;
    return _editReply(
      expectedSequence,
      cancel: cancel,
      releaseTaskBudget: () {
        if (standaloneBudgetLock case final lock?) closeGraphLock(lock);
      },
      (writer, state) async {
        if (cancel.cancelled) throw const ModelError('cancelled');
        final turn = _regenerableReply(state, runId);
        final caps = state.events
            .where(
              (e) =>
                  e['type'] == 'constraintsDeclared' && e['scope'] == 'session',
            )
            .lastOrNull;
        final accounting = caps == null ? null : engine?.orchestrator;
        final taskDirectory = _taskBudgetDirectory(accounting);
        if (caps != null) {
          standaloneBudgetLock = _lockStandaloneTaskBudget(
            taskDirectory,
            accounting,
          );
          if (accounting == null &&
              taskDirectory != null &&
              standaloneBudgetLock == null) {
            throw StateError('Cannot lock the original task ledger');
          }
          if (accounting?.tasks.hosted == true) await accounting!.tasks.flush();
          // Flushing the task ledger may have published an outstanding task.
          if (accounting?.hasLiveTasks(writer.sessionId) == true) {
            throw StateError('Session has active or unresolved work');
          }
          for (final id in _meteredTrees(state.events, _TaskReceipts())) {
            if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(id) ||
                accounting == null && standaloneBudgetLock == null ||
                !_hasTaskBudget(
                  _taskBudgetEntries(taskDirectory, accounting, id),
                )) {
              throw StateError('Reopen the original task ledger to regenerate');
            }
          }
        }

        await _regenerateReply(
          writer,
          state,
          turn: turn,
          client: client,
          cancel: cancel,
          model: model,
          outputReserve: outputReserve,
          prices: prices ?? caps?['prices'],
          sessionRemaining: caps == null
              ? null
              : () => _remaining(taskDirectory, accounting, writer.rows, caps),
        );
      },
    );
  }

  Future<void> _regenerateReply(
    SessionJournal writer,
    Transcript state, {
    required TranscriptTurn turn,
    required ModelClient client,
    required Cancellation cancel,
    required String? model,
    required int outputReserve,
    required Json? prices,
    required BudgetCeiling Function()? sessionRemaining,
  }) async {
    void checkCancellation() {
      if (cancel.cancelled) throw const ModelError('cancelled');
    }

    checkCancellation();
    final runId = turn.runId;
    if (outputReserve < 0)
      throw ArgumentError.value(outputReserve, 'outputReserve');
    final history = [
      for (final m in state.modelHistory(
        beforeRunId: runId,
        includeTools: false,
      ))
        if ((m['role'] == 'user' || m['role'] == 'assistant') &&
            m['text'] is String)
          {'role': m['role'], 'text': m['text']},
      {'role': 'user', 'text': turn.userMessage},
    ];
    const schemas = <String, Json>{};
    final input = estimateParts(
      history,
      schemas,
      instructions: client is ModelInstructions
          ? (client as ModelInstructions).instructions
          : null,
    ).values.fold(0, (a, b) => a + b);
    final attempt = newId();
    final ledger = BudgetLedger(
      'regeneration:$attempt',
      null,
      (type, data) => writer.record({'type': type, 'runId': runId, ...data}),
      const [],
      parentScope: sessionRemaining == null
          ? null
          : 'session:${writer.sessionId}',
      prices: prices,
      sessionRemaining: sessionRemaining,
    );
    Future<void> flush() async {
      if (writer case final BufferedEventLog log) await log.flush();
    }

    final credentials = <String>{
      ..._inputCredentials,
      if (client is ModelCredentialSource)
        ...(client as ModelCredentialSource).credentialValues,
    };
    String protect(String value) =>
        maskKnownCredentials(redactCredentialText(value), credentials);
    final configuredModel =
        model ?? (client is WireClient ? client.model : null);
    final identity = {
      'provider': {'adapter': protect(client.adapter)},
      if (configuredModel != null) 'model': protect(configuredModel),
    };
    checkCancellation();
    if (!ledger.reserve(
      attempt,
      input + outputReserve,
      output: outputReserve,
      purpose: 'regeneration',
    )) {
      throw ModelError(ledger.shortfall);
    }
    await flush();
    if (cancel.cancelled) {
      ledger.release(attempt, 'cancelled');
      checkCancellation();
    }

    final response = ResponseAssembler();
    String? answer;
    String? failure;
    try {
      final stream = StreamIterator(client.stream(history, schemas, cancel));
      Future<void>? stopped;
      final detach = cancel.onCancel(() {
        stopped = stream.cancel().onError((Object _, StackTrace _) {});
      });
      try {
        while (await stream.moveNext()) {
          checkCancellation();
          final event = stream.current;
          response.add(event);
          if (event is CallFragment) throw const ModelError('toolUse');
        }
        checkCancellation();
        if (response.terminal?.reason == 'toolUse') {
          throw const ModelError('toolUse');
        }
        final reply = response.finish();
        if (reply.kind != 'answer' || reply.text.trim().isEmpty) {
          throw const ModelError('incompleteResponse');
        }
        credentials.addAll(credentialValuesInText(reply.text));
        answer = protect(reply.text);
      } finally {
        detach();
        await (stopped ?? stream.cancel());
      }
    } catch (error) {
      failure = error is ModelError ? protect(error.kind) : 'protocol';
      failure = redactJournal?.call(failure) ?? failure;
    }
    ledger.settleAttempt(attempt, response, input);
    final evidence = response.accounting(
      partial: failure != null || cancel.cancelled,
    );
    if (response.responseModel case final reported?) {
      evidence['responseModel'] = protect(reported);
    }
    if (evidence['usage'] case final Json usage) {
      evidence['usage'] = {
        for (final entry in usage.entries) protect(entry.key): entry.value,
      };
    }
    // Finish accounting before the replacement's commit boundary. A cancel
    // while an asynchronous store settles usage still leaves the old answer.
    await flush();
    if (cancel.cancelled || failure != null || ledger.costOverrun) {
      final reason = cancel.cancelled ? 'cancelled' : failure ?? 'costBudget';
      writer.record({
        'type': 'replyRegenerationFailed',
        'runId': runId,
        'attemptId': attempt,
        ...identity,
        ...evidence,
        'reason': reason,
      });
      throw ModelError(reason);
    }
    writer.record({
      'type': 'replyRegenerated',
      'runId': runId,
      'attemptId': attempt,
      ...identity,
      ...evidence,
      'answer': answer!,
    });
  }

  Future<TurnOutcome> submit(
    String request,
    String task,
    Model? model,
    Future<bool> Function(Json) approve, {
    ModelClient? client,
    BindToolDependencies? bindToolDependencies,
    Map<String, Tool> tools = const {},
    PolicyGate? hostPolicy,
    bool resume = false,
    int? expectedPauseSequence,
    List<ImageContent> images = const [],
    bool logDeltas = true,
    SessionHooks? hooks,
    DateTime Function()? clock,
    String Function(String)? validateAnswer,
    int? maxTurns,
    bool nonInteractive = false,
    bool pauseOnUnansweredQuestion = true,
    bool strictLimits = false,
    void Function(Json)? onDelta,
    void Function(Json)? onThinkingDelta,
    int? costLimit,
    addCost,
    stallRepeat,
    DateTime? deadline,
    Json? prices,
    Set<String> disabled = const {},
    String Function(String, void Function(String))? redactInputEvidence,
    Duration? questionTimeout,
    Future<Json?> Function(Json)? promptQuestion,
    int? contextWindow,
    num? compactionRatio,
    int? tokenBudget,
    outputReserve,
    addTokens,
    PolicyOptions? policy,
    Cancellation? cancel,
    void Function(Json)? onEvent,
    void Function(Json)? afterEffect,
    Orchestrator? orchestrator,
    TaskEnvironment Function(
      Set<String> tools,
      PolicyGate? gate,
      DateTime? deadline,
    )?
    taskEnvironment,
  }) async {
    if (_closing != null) throw StateError('Session is closed');
    final parent = agent?.parentAuthority;
    images = List.unmodifiable(images);
    if (_expertAdmission case final admission?) {
      if (admission.request != request ||
          admission.resume != resume ||
          admission.input != requestInputDigest(task, images) ||
          addTokens != null ||
          addCost != null) {
        throw StateError('The expert submission differs from its admission.');
      }
      final limits = admission.limits;
      tokenBudget = limits.tokenBudget;
      costLimit = limits.costLimit;
      deadline = limits.deadline;
      maxTurns = limits.maxTurns;
      cancel = admission.cancel ?? cancel;
      if (!resume)
        ExpertHandoff.validatePricing(costLimit, _handoffCurrency, prices);
    }
    if (resume && images.isNotEmpty) {
      throw const FormatException('Attach images to a new turn');
    }
    TurnOutcome? duplicateResume(Transcript state, bool active) {
      if (!resume) return null;
      final row = state.events
          .where((e) => e['type'] == 'runResumed' && e['requestId'] == request)
          .lastOrNull;
      if (row == null) return null;
      agent?.checkAuthority();
      final id = row['runId'] as String;
      final status =
          state.finishes[id]?['status'] ??
          (state.pause?['runId'] == id
              ? 'paused'
              : active
              ? 'active'
              : 'interrupted');
      return TurnOutcome(
        id,
        status,
        _code(state, id, status),
        duplicate: true,
        answer: state.finishes[id]?['answer'],
      );
    }

    if (agent != null) {
      agent!.checkAuthority();
      if (model != null)
        throw ArgumentError('Named agents require a model client.');
      if (client == null) {
        client = agent!.buildClient();
      } else {
        agent!.verifyClient(client);
      }
      if (hostPolicy != null || taskEnvironment != null || hooks != null) {
        throw ArgumentError('Named agents require scoped host policy.');
      }
      policy ??= PolicyOptions(agent: agent);
    }
    if (policy?.agent != agent) throw ArgumentError('Wrong agent policy scope');
    if (policy != null && hostPolicy != null)
      throw ArgumentError('Supply one policy');
    if (_idleJobFlush case final flush?) await flush;
    late SessionJournal writer;
    try {
      writer = await _open();
    } on SessionBusy {
      final state = await read();
      final result =
          duplicateResume(state, true) ??
          duplicate(state, request, task, active: true, images: images);
      if (result != null) return result;
      rethrow;
    }
    if (_closing != null) {
      await writer.close();
      throw StateError('Session is closed');
    }
    _jobWriter = writer;
    final turnEnded = _turnEnded = Completer<void>();
    var turn = newId();
    Orchestrator? budgetRuntime;
    var ownsBudgetView = true;
    int? standaloneBudgetLock;
    final token = _turnToken = cancel ?? Cancellation();
    void Function()? releaseParent;
    Timer? timer;
    InputChannel? inputChannel;
    HarnessPolicy? gate;
    var active = false;
    final seen = <String>{};
    Future<void> closeInputs() async {
      _liveCancel = null;
      _liveInput = null;
      final channel = inputChannel;
      inputChannel = null;
      await channel?.close();
    }

    void recordCancel(String id) {
      if (!active || _activePhase(writer.rows, turn) == null || !seen.add(id))
        return;
      writer.record({
        'type': 'cancelRequested',
        'runId': turn,
        'turnId': turn,
        'requestId': id,
      });
      token.cancel();
    }

    final steering = Steering();
    final inbox = InputInbox(
      _directory,
      journal: writer,
      liveText: _protectedInputs,
      redactText: (text) {
        final discovered = <String>{
          ...?gate?.tools['mcp_invoke']?.credentialValues?.call(),
        };
        // Display filters may remove a whole header. Authority checks still
        // need the original values, even when none survive in the evidence.
        if (isCredentialText(text)) {
          discovered
            ..add(text)
            ..addAll(credentialValuesInText(text));
        }
        final evidence =
            redactInputEvidence?.call(text, discovered.add) ?? text;
        final redacted = redactJournal?.call(evidence) ?? evidence;
        final protected = isCredentialText(redacted);
        if (protected && redacted != text) {
          discovered
            ..add(redacted)
            ..addAll(credentialValuesInText(redacted));
        }
        if (steering.committingGrant &&
            discovered.any((value) => !_inputCredentials.contains(value))) {
          throw SessionBusy();
        }
        _inputCredentials.addAll(discovered);
        return protected
            ? redactedCredential
            : maskKnownCredentials(redacted, _inputCredentials);
      },
      onStatus: onEvent,
      onReceive: (e) {
        if (e['interrupt'] == true) steering.interrupt(e['inputId']);
        onEvent?.call(e);
      },
    );
    void poll() {
      try {
        agent?.checkAuthority();
      } on Object {
        token.cancel();
        timer?.cancel();
        return;
      }
      if (_directory == null || !controls.existsSync()) return;
      for (final f in controls.listSync().whereType<File>()) {
        if (p.basename(f.path).startsWith('answer-')) {
          try {
            final data = jsonDecode(f.readAsStringSync()) as Json;
            _answer(
              writer,
              data['questionId'],
              data['requestId'],
              choice: data['choice'],
              text: data['text'],
              decline: data['decline'] ?? false,
            );
          } on StateError {
            /* The first durable outcome wins. */
          } on FormatException {
            /* The submitting client observes rejection. */
          } on FileSystemException {
            /* The client withdrew its request. */
          }
          _removeAnswerRequest(f);
          continue;
        }
        if (p.basename(f.path).startsWith('revoke-') && gate != null) {
          final data = jsonDecode(f.readAsStringSync()) as Json;
          if (gate.grants.any((g) => g['grantId'] == data['grantId'])) {
            writer.record({...data, 'runId': turn});
            gate.grants.removeWhere((g) => g['grantId'] == data['grantId']);
          }
          if (f.existsSync()) f.deleteSync();
          continue;
        }
        if (p.basename(f.path).startsWith('permissionMode-$turn-') &&
            gate != null &&
            !nonInteractive) {
          final data = jsonDecode(f.readAsStringSync());
          writer.record({
            'type': 'permissionModeChanged',
            'runId': turn,
            'from': gate.permissionMode,
            'to': data['permissionMode'],
            'requestId': data['requestId'],
          });
          gate.permissionMode = data['permissionMode'];
          f.deleteSync();
          continue;
        }
        if (p.basename(f.path).startsWith('cancel-$turn-')) {
          final phase = _activePhase(writer.rows, turn);
          if (phase != null &&
              p.basename(f.path).startsWith('cancel-$turn-$phase-')) {
            final data = jsonDecode(f.readAsStringSync());
            if (agent == null && data is String) {
              _liveCancel?.call(data);
            } else if (agent != null &&
                data is Json &&
                data['request'] is String &&
                digest({'agent': data['agent']}) ==
                    digest({'agent': agent!.identity})) {
              _liveCancel?.call(data['request']);
            }
          }
          f.deleteSync();
        }
      }
    }

    try {
      releaseParent = parent?._retain(token);
      _flushJobEvents(writer);
      await _reconcileGrants(writer, policy);
      var state = _recoverCancellation(writer, onEvent);
      final prior =
          duplicateResume(state, false) ??
          duplicate(state, request, task, active: false, images: images);
      if (prior != null) return prior;
      if (_handoffParent == null &&
          _expertRequest(writer.rows, request) != null) {
        throw StateError('This request already belongs to an expert.');
      }
      final inputReceipt = state.events
          .where(
            (e) => e['type'] == 'inputReceived' && e['requestId'] == request,
          )
          .lastOrNull;
      inbox.discardUnavailableFollowUps(writer);
      final workspace = _directory != null || suppliedWorkspace != null
          ? files(state)
          : null;
      _verifyPolicy(state, workspace, hostPolicy);
      final effectScope = state.effectWorkspace ?? workspace?.root;
      if (effectScope != null) {
        final checked = <String, int>{};
        _guard(state, effectScope, checked);
        if (writer is SessionWriter && _effectRoot(state) != null) {
          final fileWriter = writer;
          fileWriter.claimEffect = (append) =>
              _claimFileEffect(state, effectScope, checked, append);
        }
      } else if (unresolvedEffects(state).firstOrNull case final row?) {
        throw UnknownEffect(row['sessionId'], row['toolCallId']);
      }

      if (repository case final WorkspaceEffectIndex index
          when effectScope != null) {
        final conflict = await index.unresolvedInWorkspace(
          effectScope,
          excluding: writer.sessionId,
        );
        if (conflict != null) {
          if (agent == null && index is WorkspaceEffectDisclosure) {
            throw await (index as WorkspaceEffectDisclosure).workspaceConflict(
              effectScope,
              conflict.sessionId,
              conflict.toolCallId,
            );
          }
          throw const WorkspaceEffectConflict();
        }
      }
      // Close what a crash left open first: a turn stuck at an approval
      // becomes a pause, which a new message must not run past.
      if (state.interrupted.isNotEmpty) {
        for (final interrupted in state.interrupted) {
          inbox.discardForTurn(writer, interrupted['runId'], 'interrupted');
        }
        for (final event in state.recoveryRecords()) writer.record(event);
        state = Transcript.fold(writer.rows);
      }
      if (inputReceipt != null) {
        inbox.verifyPending(
          inputReceipt,
          task,
          resume: resume,
          hasAttachments: images.isNotEmpty,
        );
      }
      final pause = state.pause;
      List<Json> checkpointCalls = [];
      Json? taskWait;
      final completedCalls = <String, Json>{};
      if (resume && pause == null) throw StateError('No paused turn');
      if (resume &&
          expectedPauseSequence != null &&
          pause!['sequence'] != expectedPauseSequence) {
        throw StateError('The expected paused turn is unavailable');
      }
      if (!resume && pause != null)
        return TurnOutcome(
          pause['runId'],
          'paused',
          pause['reason'] == 'awaitingAnswer' ? 8 : 7,
          answer: 'Resume or cancel the paused turn',
        );
      DateTime? expertDeadlineUpdate;
      if (resume) {
        turn = pause!['runId'];
        if (_expertAdmission != null) {
          final history = state.events.where((e) => e['runId'] == turn);
          final original = history
              .where((e) => e['type'] == 'constraintsDeclared')
              .lastOrNull;
          ExpertHandoff.validatePricing(
            original?['costMicros'],
            _handoffCurrency,
            original?['prices'],
          );
          final requested = deadline;
          DateTime? savedDeadline;
          for (final row in history) {
            if (row['deadline'] case final String saved) {
              final bound = DateTime.parse(saved);
              if (savedDeadline == null || bound.isBefore(savedDeadline)) {
                savedDeadline = bound;
              }
            }
          }
          if (savedDeadline != null &&
              (requested == null || !requested.isBefore(savedDeadline))) {
            deadline = savedDeadline;
          } else {
            expertDeadlineUpdate = requested;
          }
          if (deadline case final bound?
              when !(clock ?? wallClock)().isBefore(bound)) {
            if (expertDeadlineUpdate != null) {
              writer.record({
                'type': 'budgetExtended',
                'runId': turn,
                'deadline': bound.toIso8601String(),
                'requestId': request,
              });
            }
            return TurnOutcome(turn, 'paused', 7, answer: 'Deadline reached.');
          }
        }
        // Check before consuming the checkpoint or extending any limits,
        // even when this turn does not expose task tools.
        if (client != null) {
          final active =
              orchestrator ??
              (engine?.hasLiveTasks(writer.sessionId) == true
                  ? engine!.orchestrator
                  : null);
          active?.checkMeteredResume(turn);
        }
        final next = pause['checkpoint']['next'];
        checkpointCalls =
            ((next['calls'] ?? next['remainingCalls']) as List? ?? [])
                .cast<Json>();
        taskWait = pause['taskWait'] as Json?;
        // A later approval recovery or older deadline checkpoint can omit
        // the wait. Never treat that same invocation as a fresh admission.
        final waitingTool = const {
          'task_dispatch',
          'task_wait',
        }.contains(checkpointCalls.firstOrNull?['name']);
        if (taskWait == null && waitingTool) {
          final call = checkpointCalls.first['toolCallId'];
          taskWait = state.events.reversed
              .where(
                (row) =>
                    row['runId'] == turn &&
                    row['type'] == 'runPaused' &&
                    row['taskWait']?['toolCallId'] == call,
              )
              .firstOrNull?['taskWait'];
        }
        if (taskWait == null &&
            pause['reason'] == 'awaitingTasks' &&
            waitingTool) {
          throw StateError('Missing task wait receipt');
        }
        if (taskWait case final Json wait) {
          final saved = checkpointCalls.firstOrNull;
          if (saved == null || saved['toolCallId'] != wait['toolCallId']) {
            throw StateError('Mismatched task wait invocation');
          }
          final call = _waitingCall(state.events, turn, saved, wait);
          final runtime = orchestrator ?? engine?.orchestrator;
          final readOnly = taskEnvironment == null || runtime == null;
          final result = _validateWait(
            writer.sessionId,
            call,
            wait,
            runtime,
            readOnly: readOnly,
          );
          checkpointCalls = [call, ...checkpointCalls.skip(1)];
          if (readOnly) completedCalls[call['toolCallId']] = result;
        }
        if (next['kind'] == 'question') {
          final q = questions(
            state.events,
          ).singleWhere((q) => q['questionId'] == next['questionId']);
          if (q['status'] == 'pending') return TurnOutcome(turn, 'paused', 8);
          final call = state.calls[q['toolCallId']]!;
          if (call['type'] != 'toolFinished') {
            if (q['status'] == 'expired' &&
                !state.events.any(
                  (e) =>
                      e['type'] == 'questionClosed' &&
                      e['questionId'] == q['questionId'],
                ))
              writer.record({
                'type': 'questionClosed',
                'reason': 'expired',
                'questionId': q['questionId'],
                'runId': turn,
              });
            writer.record({
              ...call,
              'type': 'toolStarted',
              'sideEffect': 'read',
            });
            writer.record({
              ...call,
              'type': 'toolFinished',
              'result': q['answer'] ?? {'status': q['status']},
            });
          }
        }
      }
      final previousRows = state.events.where((e) => e['runId'] == turn);
      final limits = previousRows
          .where((e) => e['type'] == 'constraintsDeclared')
          .lastOrNull;
      final requestedDeadline = _expertAdmission == null
          ? (resume ? deadline : null)
          : expertDeadlineUpdate;
      if (resume) {
        tokenBudget = limits?['tokenBudget'];
        costLimit = limits?['costMicros'];
        prices = limits?['prices'];
        stallRepeat = limits?['stallRepeat'];
        if (_expertAdmission != null) {
          maxTurns = limits?['maxTurns'];
        } else {
          final previousDeadline =
              previousRows
                      .where((e) => e['deadline'] != null)
                      .lastOrNull?['deadline']
                  as String?;
          deadline ??= previousDeadline == null
              ? null
              : DateTime.parse(previousDeadline);
        }
        outputReserve ??= limits?['outputReserve'];
      }
      if ((tokenBudget != null ||
              costLimit != null ||
              deadline != null ||
              stallRepeat != null ||
              _expertAdmission != null) &&
          !resume)
        writer.record({
          'type': 'constraintsDeclared',
          'runId': turn,
          if (tokenBudget != null) 'tokenBudget': tokenBudget,
          if (costLimit != null) 'costMicros': costLimit,
          if (costLimit != null || _handoffCurrency != null) 'prices': prices,
          if (_expertAdmission != null && maxTurns != null)
            'maxTurns': maxTurns,
          if (deadline != null) 'deadline': deadline.toIso8601String(),
          if (stallRepeat != null) 'stallRepeat': stallRepeat,
          'outputReserve': outputReserve ?? 8192,
        });
      final topUp = addTokens != null || addCost != null;
      if (topUp &&
          (!resume ||
              addTokens != null && (tokenBudget == null || addTokens <= 0) ||
              addCost != null && costLimit == null))
        throw FormatException('Expected a positive top-up on a budgeted turn');
      if (parent?._deadline case final inherited?
          when deadline == null || inherited.isBefore(deadline)) {
        deadline = inherited;
      }
      if (state.events.length != writer.length)
        state = Transcript.fold(writer.rows);
      active = true;
      _liveCancel = (id) {
        final prior = _cancelledTurn(writer.rows, id);
        if (prior != null) return prior;
        if (!active || token.cancelled) return null;
        if (_activePhase(writer.rows, turn) == null) return null;
        recordCancel(id);
        return turn;
      };
      token.signal.then((_) {
        if (active && seen.isEmpty) recordCancel(newId());
      });
      if (_directory != null || agent != null) {
        timer = Timer.periodic(
          const Duration(milliseconds: 100),
          (_) => poll(),
        );
      }
      if (policy != null && _directory == null) {
        gate = HarnessPolicy.hosted(
          policy,
          _scope(state, workspace),
          files: workspace,
          sessionScope: writer.sessionId,
          history: state.events,
          record: (e) => writer.record({'runId': turn, ...e}),
        );
      } else if (policy != null) {
        gate = createPolicy(
          policy,
          workspace!,
          store?.directory,
          directory,
          state.events,
          (e) => writer.record({'runId': turn, ...e}),
          sessionJobs: _jobs,
          recordBackgroundEvent: (context, type, data) =>
              _recordJobEvent(writer, context, type, data),
          check: (call) async {
            if (!active) return;
            poll();
            if (Platform.environment['HARNESS_TEST_HOLD_BEFORE'] ==
                'execution') {
              controls.createSync();
              final marker = File(
                p.join(controls.path, 'held-${call['toolCallId']}'),
              )..createSync();
              while (active && marker.existsSync() && !token.cancelled) {
                await Future<void>.delayed(const Duration(milliseconds: 50));
              }
            }
            if (active) poll();
          },
        );
      }
      if (hostPolicy is HarnessPolicy) await hostPolicy.initialize();
      await gate?.initialize();
      gate?.rules?.history();
      final sessionLimit = state.events
          .where(
            (e) =>
                e['type'] == 'constraintsDeclared' && e['scope'] == 'session',
          )
          .lastOrNull;
      // Disabling task tools for this turn must not erase prior child costs.
      final restoreTree = resume && (tokenBudget != null || costLimit != null);
      final accounting =
          taskEnvironment != null ||
              sessionLimit != null ||
              restoreTree ||
              (orchestrator?.hasLiveTasks(writer.sessionId) ??
                  engine?.hasLiveTasks(writer.sessionId) ??
                  false)
          ? orchestrator ?? engine?.orchestrator
          : null;
      final taskRuntime = taskEnvironment == null ? null : accounting;
      final taskDependencies = accounting?.tasks.hosted == true
          ? accounting!.tasks.flush
          : null;
      final dependencies = parent == null
          ? taskDependencies
          : () async {
              await parent._flush();
              if (taskDependencies != null) await taskDependencies();
            };
      // Reserve the id while dependencies flush without opening input delivery.
      if (client != null) _startingInputRequest = request;
      if (dependencies != null) await dependencies();
      final baseTools = _sessionTools(
        gate,
        workspace,
        tools,
        disabled,
        client == null ? null : () => writer.rows,
      );
      if (agent case final binding?) {
        baseTools.removeWhere((name, tool) => !binding.allowsTool(name, tool));
      }
      for (final call in checkpointCalls) {
        final tool = baseTools[call['name']];
        if (!fileToolNames.contains(call['name'])) continue;
        if (requiresLocalFiles(call) != (tool?.workspaceRoot != null)) {
          throw const FormatException('Checkpoint tool workspace changed');
        }
      }
      if (taskEnvironment != null && workspace != null)
        verifyWorkspaceRoot(workspace.root);
      // Use the same trusted configuration for preflight and execution.
      final environment = taskRuntime == null || taskEnvironment == null
          ? null
          : taskEnvironment(
              baseTools.entries
                  .where(
                    (entry) =>
                        entry.value.metaFor(entry.key).visibility ==
                        ToolVisibility.model,
                  )
                  .map((entry) => entry.key)
                  .toSet(),
              gate,
              deadline,
            ).protectEvidence(
              (value) => maskKnownCredentials(
                redactJournal?.call(value) ?? value,
                _inputCredentials,
              ),
              scalar: hasInputCredentialScalar,
            );
      if (resume) {
        Orchestrator.verifyCheckpointRoles(
          pause!['checkpoint'] as Json,
          checkpointCalls,
          taskWait,
          environment,
        );
        if (environment != null && taskWait != null) {
          taskRuntime!.verifyRestoredWaitRoles(
            writer.sessionId,
            environment,
            taskWait,
            call: checkpointCalls.first,
            policy: hostPolicy ?? gate,
          );
        }
      }
      if (_directory != null)
        InputPolicy.bind(
          directory,
          workspace!.root,
          writer,
          offlineInputPolicy,
          hasCredentials:
              redactJournal != null ||
              gate?.tools.values.any((tool) => tool.credentialValues != null) ==
                  true,
        );
      if (client != null) {
        _liveInput = (input) {
          AgentBinding.verify(writer.rows, agent);
          if (!active || token.cancelled) {
            throw StateError('No active turn to steer');
          }
          // Admission may await another ledger before runStarted exists.
          if (input['requestId'] == request) {
            final prior = inbox.received(writer.rows, input);
            if (prior != null) return prior;
            throw const FormatException(
              'Request id belongs to the starting turn',
            );
          }
          return inbox.record(writer, input, turn);
        };
        _startingInputRequest = null;
        if (_directory != null)
          inputChannel = await inbox.listen((input) {
            if (_liveInput == null ||
                !active ||
                token.cancelled ||
                input['target'] != null && input['target'] != turn) {
              throw const FormatException(
                'Input addressed to an inactive turn',
              );
            }
            if (digest({'agent': input['agent']}) !=
                digest({'agent': agent?.identity})) {
              throw const FormatException(
                'Input belongs to another agent scope',
              );
            }
            _liveInput!(input);
          });
      }
      if (requestedDeadline != null)
        writer.record({
          'type': 'budgetExtended',
          'runId': turn,
          'deadline': requestedDeadline.toIso8601String(),
          'requestId': request,
        });
      if (topUp &&
          !previousRows.any(
            (e) => e['type'] == 'budgetExtended' && e['requestId'] == request,
          ))
        writer.record({
          'type': 'budgetExtended',
          'runId': turn,
          'scope': 'turn:$turn',
          if (addTokens != null) 'tokens': addTokens,
          if (addCost != null) 'costMicros': addCost,
          'requestId': request,
        });
      if (state.events.length != writer.length)
        state = Transcript.fold(writer.rows);
      final rows = state.events.where((e) => e['runId'] == turn);
      final extensions = rows
          .where((e) => e['type'] == 'budgetExtended')
          .fold<int>(0, (v, e) => v + (e['tokens'] as int? ?? 0));
      budgetRuntime = restoreTree ? accounting : taskRuntime;
      final taskDirectory = _taskBudgetDirectory(accounting);
      // A turn-only limit still needs prior receipts to identify replays.
      final receipts = _TaskReceipts();
      final requiredTrees =
          client != null &&
              (sessionLimit != null ||
                  restoreTree ||
                  resume && taskRuntime != null)
          ? _meteredTrees(state.events, receipts)
          : <String>{};
      if (sessionLimit == null) {
        requiredTrees.removeWhere((id) => !restoreTree || id != turn);
      }
      final standaloneTree =
          restoreTree && accounting == null && requiredTrees.contains(turn);
      if (client != null && (sessionLimit != null || standaloneTree)) {
        standaloneBudgetLock = _lockStandaloneTaskBudget(
          taskDirectory,
          accounting,
        );
      }
      List<Json>? standaloneEntries;
      for (final id in requiredTrees) {
        if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(id) ||
            accounting == null && standaloneBudgetLock == null) {
          throw StateError('Reopen the original task ledger to resume');
        }
        final entries = _taskBudgetEntries(taskDirectory, accounting, id);
        if (!_hasTaskBudget(entries)) {
          throw StateError('Missing task reservations');
        }
        if (standaloneTree && id == turn) standaloneEntries = entries;
      }

      // rows may be a snapshot. Keep a separate projection: claims count
      // immediately, while releases and settlements follow commit receipts.
      bool budgetEvent(Json e) =>
          e['type'] == 'runStarted' ||
          e['reservationId'] != null ||
          e['type'] == 'runFinished' && e['status'] == 'branched' ||
          e['taskWait'] != null ||
          e['type'] == 'toolFinished' && e['name'] == 'task_dispatch';
      final history = [
        if (sessionLimit != null ||
            accounting != null ||
            _handoffBudget != null)
          for (final e in writer.rows)
            if (budgetEvent(e)) e,
        if (!resume) {'type': 'runStarted', 'runId': turn},
      ];
      var caps = sessionLimit;
      BudgetCeiling sessionRemaining() =>
          _handoffBudget?.call(history) ??
          _remaining(taskDirectory, accounting, history, caps);

      // Only detached children need another read. Use the session lease so
      // an independent cap update cannot race the reservation decision.
      Future<bool?> detached(
        bool Function() reserve,
        bool Function() stopped,
      ) async {
        if (stopped()) return false;
        final SessionJournal current;
        try {
          current = await repository.open();
        } on SessionBusy {
          // Only acquisition is retryable. Never repeat a charge or close.
          return null;
        }
        try {
          final snapshot = current.rows;
          caps = snapshot
              .where(
                (e) =>
                    e['type'] == 'constraintsDeclared' &&
                    e['scope'] == 'session',
              )
              .lastOrNull;
          history
            ..clear()
            ..addAll(snapshot.where(budgetEvent));
          return !stopped() && reserve();
        } finally {
          await current.close();
        }
      }

      // The repository serializes detached admissions across instances.
      // Each child can stop waiting independently of its siblings.
      FutureOr<bool?> guardReservation(
        bool Function() reserve,
        bool Function() stopped,
      ) {
        if (ownsBudgetView) return !stopped() && reserve();
        return detached(reserve, stopped);
      }

      accounting?.updateSessionBudget(
        writer.sessionId,
        sessionRemaining,
        guard: guardReservation,
      );

      final tokenLimit = tokenBudget == null ? null : tokenBudget + extensions;
      final extendedCost = costLimit == null
          ? null
          : costLimit +
                rows
                    .where((e) => e['type'] == 'budgetExtended')
                    .fold<int>(0, (n, e) => n + (e['costMicros'] as int? ?? 0));
      var treeBound =
          !resume ||
          rows.any(
            (e) =>
                e['type'] == 'taskTreeBound' ||
                e['type'] == 'budgetReserved' && e['taskTree'] == true,
          );
      void publish(String type, Json data) {
        if (type == 'budgetReserved' && budgetRuntime != null) treeBound = true;
        final e = writer.record({
          'type': type,
          'runId': turn,
          ...data,
          if (type == 'budgetReserved' && budgetRuntime != null)
            'taskTree': true,
        });
        final charge =
            type == 'budgetReserved' ||
                type == 'budgetReleased' ||
                type == 'budgetSettled'
            ? <String, dynamic>{
                ...e,
                if (e['actual'] case final Json actual)
                  'actual': Map.of(actual),
              }
            : null;
        if (type == 'budgetReserved') history.add(charge!);
        writer.afterCommit(() {
          if (charge != null && type != 'budgetReserved') history.add(charge);
          onEvent?.call(e);
        });
      }

      void record(String type, Json data) {
        // A synchronous file session must not promise a tree reservation
        // that exists only in the asynchronous task writer's pending batch.
        if (type == 'budgetReserved' && budgetRuntime?.tasks.hosted == true) {
          budgetRuntime!.tasks.afterCommit(() => publish(type, data));
        } else {
          publish(type, data);
        }
      }

      final ledger =
          client == null ||
              tokenLimit == null &&
                  extendedCost == null &&
                  sessionLimit == null &&
                  taskRuntime == null &&
                  _handoffBudget == null &&
                  parent == null
          ? null
          : BudgetLedger(
              'turn:$turn',
              tokenLimit,
              record,
              rows,
              parentScope: sessionLimit == null
                  ? null
                  : 'session:${writer.sessionId}',
              prices: prices ?? sessionLimit?['prices'],
              costLimit: extendedCost,
              shared: parent?._ledger,
              independentPrices: parent != null,
              sessionRemaining:
                  sessionLimit != null ||
                      taskRuntime != null ||
                      _handoffBudget != null
                  ? sessionRemaining
                  : null,
            );
      if (standaloneEntries case final entries?) {
        final parent = Orchestrator.sessionUsage(null, rows);
        final combined = Orchestrator.sessionUsage(
          null,
          rows,
          budgets: {turn: entries},
        );
        ledger!.settled += combined.tokens - parent.tokens;
        ledger.spent += combined.costMicros - parent.costMicros;
      }
      ledger?.guardReservation = guardReservation;
      final tree = budgetRuntime?.budget(
        turn,
        ledger,
        owner: writer.sessionId,
        parentHistory: rows,
      );
      final scope = environment == null
          ? null
          : TaskScope(
              sessionId: writer.sessionId,
              runId: turn,
              environment: environment,
              budget: tree!,
            );
      final continuations = writer.continuations;
      Future<void> commitContext() async {
        if (dependencies != null) await dependencies();
        if (writer case final BufferedEventLog journal) await journal.flush();
      }

      if (agent case final bound? when ledger != null && gate != null) {
        final parentGate = gate;
        _delegation = AgentParentAuthority._live(
          sessionId: writer.sessionId,
          binding: bound,
          policy: parentGate,
          turnTools: Set.unmodifiable(baseTools.keys),
          turnCancellation: token,
          permissionMode: () => parentGate.permissionMode,
          ledger: ledger,
          deadline: deadline,
          flush: commitContext,
          verifyLive: () {
            if (!active ||
                token.cancelled ||
                _activePhase(writer.rows, turn) == null ||
                deadline != null &&
                    !(clock ?? wallClock)().isBefore(deadline)) {
              throw StateError('Parent agent turn is no longer active.');
            }
          },
        );
      }

      void Function(Json)? scopedOutput(void Function(Json)? output) {
        if (output == null || agent == null) return output;
        return (event) {
          try {
            agent!.checkAuthority();
          } catch (_) {
            token.cancel();
            return;
          }
          output(event);
        };
      }

      final run = Run(
        checkAuthority: agent?.checkAuthority,
        commitDependencies: dependencies,
        hooks: hooks,
        validateAnswer: validateAnswer,
        maxTurns: maxTurns,
        nonInteractive: nonInteractive,
        pauseOnUnansweredQuestion: pauseOnUnansweredQuestion,
        strictLimits: strictLimits,
        redactInputEvidence: redactInputEvidence,
        redactCredentialEvidence: scope?.environment.redact ?? redactJournal,
        redactScalar: scope?.environment.redactScalar,
        steering: steering,
        questionTimeout: questionTimeout,
        inputReceipt: inputReceipt,
        taskMetered: scope == null ? null : tree?.ledger != null,
        // An unmetered checkpoint may contain a fresh dispatch before
        // the first parent model request. Commit both sides of the binding
        // at the normal prepare barrier. Only a committed terminal task
        // matching its journaled origin can bypass this zero-cost binding.
        bindTaskDispatch: scope == null || tree?.ledger == null
            ? null
            : (call, arguments) async {
                if (treeBound) return;
                final request = TaskRequest(arguments, defaultKey: call);
                final tasks = taskRuntime!.tasks;
                final prior = request.previous(tasks, writer.sessionId, null);
                final committed = prior == null
                    ? null
                    : tasks.committed(prior.id);
                try {
                  // The existing key may be reused or rejected for a different
                  // request. Persist its terminal owner before either outcome.
                  final proof = receipts.terminalProof(committed);
                  if (proof != null) {
                    final identity = request.identity(writer.sessionId, null);
                    record('taskTerminalObserved', {
                      'toolCallId': call,
                      'taskInvocation': {
                        'idempotencyKey': identity.key,
                        'requestDigest': identity.fingerprint,
                        'reuse': identity.matches(proof),
                      },
                      'taskReceipt': proof,
                    });
                    return;
                  }
                  tree!.ledger!.emit('taskTreeOpened', {});
                  if (dependencies != null) await dependencies();
                  record('taskTreeBound', {});
                  treeBound = true;
                } catch (e) {
                  throw HostFailure('task budget', e);
                }
              },
        fileRoot: _directory == null && state.fileRoot == null
            ? workspace?.root
            : null,
        evidenceCredentials: _inputCredentials,
        finalizeInputs: client == null
            ? null
            : (status) async {
                await closeInputs();
                inbox.discardForTurn(
                  writer,
                  turn,
                  status,
                  keepFollowUps: status == 'completed',
                );
              },
        bindToolDependencies: bindToolDependencies,
        dependencyEvents: resume ? state.events : const [],
        checkpointCalls: checkpointCalls,
        checkpointTaskRole: scope == null
            ? null
            : (call) =>
                  Orchestrator.checkpointTaskRole(call, scope.environment),
        completedCalls: completedCalls,
        toolCheckpoint: taskWait,
        externalWakeIds:
            resume &&
                taskWait?['hostResume'] is Json &&
                request == externalResumeRequest(pause!)
            ? taskRuntime?.readyExternalWakeIds(writer.sessionId, taskWait!)
            : null,
        batchCheckpointAudit: expectedPauseSequence != null,
        logDeltas: logDeltas,
        onDelta: scopedOutput(onDelta),
        onThinkingDelta: scopedOutput(onThinkingDelta),
        respond: promptQuestion == null
            ? null
            : (q) async {
                final answer = promptQuestion(q);
                while (true) {
                  final result = await Future.any<Object?>([
                    answer,
                    Future.delayed(
                      const Duration(milliseconds: 100),
                      () => false,
                    ),
                    token.signal.then((_) => false),
                  ]);
                  poll();
                  final current = questions(
                    writer.rows,
                  ).singleWhere((row) => row['questionId'] == q['questionId']);
                  if (current['answer'] != null)
                    return current['answer'] as Json;
                  if (current['status'] == 'expired' || token.cancelled) {
                    final reason = token.cancelled ? 'cancelled' : 'expired';
                    writer.record({
                      'type': 'questionClosed',
                      'questionId': q['questionId'],
                      'reason': reason,
                      'runId': turn,
                    });
                    return {'status': reason};
                  }
                  if (result == null) return null;
                  if (result is Json)
                    return _answer(
                          writer,
                          q['questionId'],
                          newId(),
                          client: 'cli-prompt',
                          choice: result['choice'],
                          text: result['text'],
                          decline: result['decline'] ?? false,
                        )['answer']
                        as Json;
                }
              },
        saveContinuation: continuations.save,
        deadline: deadline,
        stallRepeat: stallRepeat,
        planner: client == null
            ? null
            : ContextPlanner(
                contextWindow ?? 128000,
                outputReserve ?? 8192,
                () => writer.rows,
                record,
                client,
                ledger: ledger,
                deadline: deadline,
                commit: writer is BufferedEventLog || dependencies != null
                    ? commitContext
                    : null,
                checkAuthority: agent?.checkAuthority,
                modelIdentity: _attemptModel(policy),
                compactionRatio: compactionRatio?.toDouble() ?? 0.8,
              ),
        pendingInputs: client == null
            ? null
            : () {
                final inputs = inbox.apply(writer, turn);
                steering.inputId = null;
                return inputs;
              },
        resumed: resume,
        ledger: ledger,
        outputReserve: outputReserve ?? 8192,
        clock: clock ?? wallClock,
        policy: hostPolicy ?? gate,
        decide: policy?.decide,
        decideWithReason: policy?.decideWithReason,
        log: writer,
        model: model,
        client: client,
        modelIdentity: _attemptModel(policy),
        history: state.modelHistory(
          checkpointCalls: checkpointCalls,
          restoreContinuation: (e) => continuations.read(e, client?.adapter),
        ),
        requestId: request,
        tools: {...baseTools, if (scope != null) ...taskRuntime!.tools(scope)},
        approve: (proposal) async {
          final decision = await approve(proposal);
          if (active) poll();
          return decision;
        },
        cancellation: token,
        observe: (event) {
          if (event['type'] == 'runStarted' && inputReceipt != null) {
            inbox.consume(inputReceipt);
          }
          if (agent != null &&
              const {
                'modelResponded',
                'modelOutputDelta',
                'runFinished',
              }.contains(event['type']) &&
              (event['type'] != 'runFinished' || event['answer'] != null)) {
            try {
              agent!.checkAuthority();
            } catch (_) {
              token.cancel();
              return;
            }
          }
          onEvent?.call(event);
        },
        beforeEffect: (_) => poll(),
        afterEffect: afterEffect,
      );
      final status =
          await (engine?.execute(run, task, runId: turn, images: images) ??
              run.execute(task, runId: turn, images: images));
      try {
        agent?.checkAuthority();
      } catch (_) {
        return TurnOutcome(turn, 'cancelled', 3);
      }
      final end = Transcript.fold(writer.rows);
      return TurnOutcome(
        turn,
        status,
        _code(end, turn, status),
        answer: end.finishes[turn]?['answer'],
      );
    } finally {
      _liveCancel = null;
      _liveInput = null;
      _startingInputRequest = null;
      active = false;
      timer?.cancel();
      try {
        await _delegation?._close();
        _delegation = null;
        if (inputChannel != null) await closeInputs();
        if (_directory != null && controls.existsSync()) {
          for (final f in controls.listSync()) {
            if (p.basename(f.path).startsWith('cancel-$turn-')) f.deleteSync();
          }
        }
      } finally {
        _jobWriter = null;
        _turnToken = null;
        try {
          await writer.close();
        } finally {
          releaseParent?.call();
          ownsBudgetView = false;
          _turnEnded = null;
          turnEnded.complete();
          budgetRuntime?.releaseBudget(turn);
          if (standaloneBudgetLock case final lock?) closeGraphLock(lock);
        }
      }
    }
  }

  Json observation(Json call, Workspace workspace) {
    final args = call['arguments'];
    final expected =
            call['expectedVersion'] ?? args['expectedVersion'] ?? 'absent',
        proposed =
            call['proposedVersion'] ??
            sha256.convert(utf8.encode(args['content'])).toString(),
        observed = workspace.observe(args['path']);
    return {
      'expectedVersion': expected,
      'proposedVersion': proposed,
      'observedVersion': observed,
      'outcome': observed == proposed
          ? 'applied'
          : observed == expected
          ? 'notApplied'
          : 'diverged',
    };
  }

  Future<Json> reconcile(
    String callId,
    String request, {
    bool terminate = false,
  }) async {
    final writer = await _open();
    try {
      final state = Transcript.fold(writer.rows);
      final call = state.calls[callId];
      if (call?['type'] == 'toolReconciled') return call!;
      if (call == null || !unresolvedEffects(state).contains(call))
        throw StateError('No unresolved write with that ID');
      final workspace = _directory != null || suppliedWorkspace != null
          ? files(state)
          : null;
      final localWrite = isWrite(call) && requiresLocalFiles(call);
      if (workspace == null && localWrite) {
        throw StateError(
          'Supply the recorded workspace to reconcile file writes',
        );
      }
      final command = isCommandTool(call['name']);
      final spawn = state.spawnFor(callId);
      final external = call['capability'] != null;
      final evidence = command
          ? commandObservation(spawn)
          : external || workspace == null || !localWrite
          ? {'outcome': 'unknown'}
          : observation(call, workspace);
      if (external && terminate) {
        throw StateError('External process identity cannot be verified');
      }
      if (command && terminate) {
        if (Platform.isWindows)
          throw StateError('Process identity cannot be verified on Windows');
        if (evidence['processAlive'] != true ||
            spawn?['processGroup'] == null ||
            processGroup(spawn!['pid']) != spawn['processGroup'])
          throw StateError('Process identity could not be verified');
        evidence['cleanup'] = {
          'remaining': await terminateGroup(spawn['processGroup']),
        };
        evidence['terminated'] = true;
      }
      if (command && spawn != null && call['result']?['status'] == 'running') {
        writer.record({...spawn, 'type': 'jobReconciled', ...evidence});
      }
      final result = {
        ...call,
        ...evidence,
        'type': 'toolReconciled',
        'requestId': request,
        'result': {
          'status': 'unknown',
          if (command)
            ...evidence
          else ...{
            'reconciliation': evidence['outcome'],
            'version': evidence['observedVersion'],
          },
        },
      };
      final recorded = writer.record(result);
      final updated = Transcript.fold(writer.rows);
      if (unresolvedEffects(updated).isEmpty) {
        for (final e in updated.recoveryRecords()) writer.record(e);
      }
      return recorded;
    } finally {
      await writer.close();
    }
  }
}
