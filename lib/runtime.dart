import 'dart:async';
import 'dart:math';
import 'dart:convert';
import 'src/task_wait.dart';
import 'src/evidence_scope.dart';
import 'src/digest.dart' show digest;
import 'capability.dart';
import 'approval_coordinator.dart';
import 'credential_redaction.dart';
import 'package:crypto/crypto.dart';
import 'mcp_evidence.dart';
import 'model.dart';
import 'output_schema.dart';
import 'budget.dart';
import 'context.dart';
import 'hooks.dart';

part 'src/tool_dependencies.dart';

typedef Json = Map<String, dynamic>;
typedef Model =
    Future<Reply> Function(List<Json> history, Map<String, Json> schemas);
// Snapshots separate model-owned input from pending approvals and journal data.
dynamic _freeze(dynamic value) {
  if (value is Map<String, dynamic>)
    return Map<String, dynamic>.unmodifiable(
      value.map((key, item) => MapEntry(key, _freeze(item))),
    );
  if (value is List) return List.unmodifiable(value.map(_freeze));
  if (value == null || value is String || value is num || value is bool)
    return value;
  throw ArgumentError('Expected a JSON value');
}

String requestInputDigest(String message, List<ImageContent> images) => sha256
    .convert(
      utf8.encode(
        images.isEmpty
            ? message
            : jsonEncode([message, for (final image in images) image.toJson()]),
      ),
    )
    .toString();

String newId() {
  final random = Random.secure();
  return List.generate(
    16,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

class RequestedTool {
  final String name;
  final Json arguments;
  final String? providerId;
  final Json? argumentsError;
  RequestedTool(
    this.name,
    this.arguments, {
    this.providerId,
    this.argumentsError,
  });
}

class Reply {
  final String kind, text;
  final List<RequestedTool> calls;
  Reply.answer(this.text) : kind = 'answer', calls = const [];
  Reply.incomplete(this.text) : kind = 'incomplete', calls = const [];
  Reply.call(String name, Json arguments, {String? providerId})
    : this.calls([RequestedTool(name, arguments, providerId: providerId)]);
  Reply.calls(List<RequestedTool> requests)
    : kind = 'call',
      text = requests.map((r) => r.name).join(', '),
      calls = List.unmodifiable(requests) {
    if (calls.isEmpty)
      throw FormatException('Expected at least one tool request');
  }
  Json get arguments => calls.isEmpty ? {} : calls.single.arguments;
  String? get providerId => calls.isEmpty ? null : calls.single.providerId;
}

class Cancellation {
  /// [expired] checks a wall-clock limit before an event-loop timer can run.
  Cancellation({bool Function()? expired}) : _expired = expired;

  final bool Function()? _expired;
  final _signal = Completer<void>();
  final _listeners = <void Function()>{};
  void cancel() {
    if (_signal.isCompleted) return;
    _signal.complete();
    final listeners = _listeners.toList();
    _listeners.clear();
    for (final listener in listeners) {
      listener();
    }
  }

  /// Registers a synchronous cancellation observer. Returns its removal callback.
  void Function() onCancel(void Function() listener) {
    if (cancelled) {
      listener();
    } else {
      _listeners.add(listener);
    }
    return () => _listeners.remove(listener);
  }

  bool get cancelled => _signal.isCompleted || (_expired?.call() ?? false);
  Future<void> get signal => _signal.future;
}

class Steering {
  // During the rule transaction, a new protected input cannot change
  // what is safe to persist. Existing receipts can still be replayed.
  bool committingGrant = false;
  String? inputId;
  Cancellation? attempt;
  void interrupt(String id) {
    inputId = id;
    attempt?.cancel();
  }
}

class ToolFailure implements Exception {
  final String reason;
  final Json details;
  ToolFailure(this.reason, [this.details = const {}]);
  @override
  String toString() => reason;
}

class Conflict implements Exception {}

/// A tool checkpoint releases the active run and can be replayed with its
/// original call ID when the host observes the supplied readiness condition.
final class ToolSuspension implements Exception {
  const ToolSuspension(this.reason, this.details);
  final String reason;
  final Json details;
}

/// The tool may have performed an effect. Stop the turn without retrying.
final class EffectOutcomeUnknown implements Exception {
  final String reason;
  const EffectOutcomeUnknown(this.reason);
}

enum SideEffect { read, write, exec }

enum ToolVisibility { model, host }

class Principal {
  final String role;
  const Principal.agent(this.role);
  Json toJson() => {'kind': 'agent', 'role': role};
}

class ToolMeta {
  final String name, version, resourceKind;
  final SideEffect sideEffect;
  final ToolVisibility visibility;
  final bool idempotent;
  const ToolMeta(
    this.name,
    this.version,
    this.sideEffect, {
    this.resourceKind = 'none',
    this.visibility = ToolVisibility.model,
    this.idempotent = false,
  });
  int get major => int.parse(version.split('.').first);
  Json toJson() => {
    'name': name,
    'version': version,
    'sideEffect': sideEffect.name,
    'visibility': visibility.name,
    'resourceKind': resourceKind,
    'idempotent': idempotent,
  };
}

class ToolContext {
  final Cancellation cancellation;
  final void Function(String, Json) emit;
  final Json? resource;
  final int? effectiveTimeoutMs;
  final CapabilityInvocation? invocation;

  /// Metadata from the model-visible tool registry for this run.
  final List<Json> toolInventory;
  final Json? checkpoint;
  ToolContext(
    this.cancellation,
    this.emit, [
    this.resource,
    this.effectiveTimeoutMs,
    this.invocation,
    this.toolInventory = const [],
    this.checkpoint,
  ]);
}

abstract interface class ConnectedToolRegistry {
  Future<Map<String, Tool>> connectedTools();
}

abstract interface class RefreshablePolicy {
  Future<void> refresh(String name, Json arguments);
}

/// An adapter failed. Keep backend diagnostics out of model-visible results.
class HostFailure implements Exception {
  HostFailure(this.source, this.cause);
  final String source;
  final Object cause;
  @override
  String toString() => 'Host unavailable ($source)';
}

abstract interface class ModelToolPolicy {
  bool get filterModelTools;
  Future<void> refreshModelToolRules();
  bool mayAdvertise(String name, Tool tool);
}

abstract interface class WorkspaceGrantPolicy {
  Future<Json> grantBinding(String name, Json decision, Json call);
  Future<void> refreshRules();
}

abstract interface class PolicyGate {
  Json decision(String name, Tool tool, Json args);
  List<String> offers(Json decision);
  FutureOr<Json> persist(String answer, String name, Json decision, Json call);
  Json snapshot();

  /// Refresh authority before a possible effect. This can run repeatedly
  /// for one call, including after a journal commit. Keep it idempotent.
  Future<void> beforeExecution(Json call);
  String get role;
}

const fileToolNames = {
  'list_dir',
  'glob_files',
  'search_text',
  'read_file',
  'write_file',
  'edit_file',
  'delete_file',
};

class Tool {
  /// Canonical root of a built-in file tool. Virtual host tools leave it null.
  final String? workspaceRoot;
  final Json Function(Json) execute;
  final Json schema;

  /// Canonical arguments offered to models. Validation can also accept legacy calls.
  final Json modelSchema;
  final ToolMeta? meta;
  final Future<Json> Function(Json, ToolContext)? start;
  final FutureOr<void> Function(Json, ToolContext)? prepare;
  ToolMeta metaFor(String name) =>
      meta ??
      ToolMeta(
        name,
        '0.0.0',
        diff == null ? SideEffect.read : SideEffect.write,
        idempotent: diff == null,
      );
  final String Function(Json)? diff, proposedVersion;

  /// Pins an omitted version before preview, approval and effect journaling.
  final String Function(Json)? resolveExpectedVersion;
  final void Function(Json)? validate;
  final CapabilityResource Function(Json)? resolveCapability;

  /// Roles that may receive metadata for a scoped tool. Omission keeps
  /// scoped metadata out of discovery without changing invocation checks.
  final Set<String>? discoveryRoles;
  final Iterable<String> Function()? credentialValues;
  bool discoverableBy(String? role) =>
      resolveCapability == null || (discoveryRoles?.contains(role) ?? false);
  Tool(
    this.execute, {
    this.workspaceRoot,
    this.schema = const {},
    Json? modelSchema,
    this.meta,
    this.start,
    this.prepare,
    this.diff,
    this.proposedVersion,
    this.resolveExpectedVersion,
    this.validate,
    this.resolveCapability,
    this.discoveryRoles,
    this.credentialValues,
  }) : modelSchema = modelSchema ?? schema;
}

/// A capability supplied by a live connection. Its descriptor can change
/// between model requests.
class ConnectedTool extends Tool {
  ConnectedTool(
    super.execute, {
    required super.schema,
    required super.modelSchema,
    required super.meta,
    required super.resolveCapability,
    required super.discoveryRoles,
    required super.credentialValues,
    required super.start,
  });
}

abstract interface class EventLog {
  String get sessionId;
  int get length;
  void append(Json event);
}

/// A session journal can commit adjacent checkpoint audit rows together.
/// Other appends commit any pending rows before returning.
abstract interface class CheckpointAuditLog implements EventLog {
  void appendCheckpointAudit(Json event);
  void syncCheckpointAudit();
}

/// Synchronous producers reserve sequence numbers immediately. Run waits for
/// persistence before crossing a model, approval, prepare or execution boundary.
abstract interface class BufferedEventLog implements EventLog {
  Future<void> flush();
}

abstract interface class CommitNotifications {
  void afterCommit(void Function() notify);
}

// Preserve the original exception across the tool and provider error handlers.
class _JournalFailure {
  _JournalFailure(this.cause, this.stack);
  final Object cause;
  final StackTrace stack;
}

Map<String, Json> modelSchemas(Map<String, Tool> tools, String? role) =>
    Map.unmodifiable({
      for (final entry in tools.entries)
        if (entry.value.metaFor(entry.key).visibility == ToolVisibility.model &&
            entry.value.discoverableBy(role))
          entry.key: _freeze(entry.value.modelSchema) as Json,
    });

class MemoryLog implements EventLog {
  @override
  final String sessionId = newId();
  final events = <Json>[];
  @override
  int get length => events.length;
  @override
  void append(Json event) => events.add(event);
}

/// The host's answer to a single approval request.
class ApprovalDecision {
  final String grant;
  final String? reason;
  const ApprovalDecision(this.grant, {this.reason});
}

class Run {
  final Set<String>? evidenceCredentials;
  final String Function(String, void Function(String))? redactInputEvidence;
  final String Function(String)? redactCredentialEvidence;
  final bool Function(Object?)? redactScalar;
  final List<Json> history;
  final String? requestId;
  final void Function(Json)? beforeEffect, afterEffect;
  final PolicyGate? policy;
  final Future<String> Function(Json)? decide;

  /// When supplied, replaces [decide]. A denial returns the optional feedback
  /// with the tool result. Without explicit prerequisites it also skips
  /// the remaining calls in the response.
  final Future<ApprovalDecision> Function(Json)? decideWithReason;
  final Future<void> Function()? shutdown, onPause;
  final EventLog log;
  final Model? model;
  final ModelClient? client;
  final Json? modelIdentity;
  final Steering? steering;
  final bool logDeltas, nonInteractive, strictLimits, pauseOnUnansweredQuestion;
  final SessionHooks? hooks;
  final String Function(String)? validateAnswer;

  /// Validates complete final answers and suppresses unvalidated text deltas.
  final OutputSchema? outputSchema;
  final int maxOutputRepairs;
  final bool preferNativeOutput;
  final void Function(Json)? onDelta;

  /// Ephemeral thinking text. See [onDelta] for answer text.
  final void Function(Json)? onThinkingDelta;
  final List<Json> Function()? pendingInputs;
  final Json? inputReceipt;
  final String? fileRoot;
  final bool? taskMetered;
  final FutureOr<void> Function(String key)? beforeTaskDispatch;

  /// Bind the validated, post-hook request before a task can be started.
  final FutureOr<void> Function(String callId, Json arguments)?
  bindTaskDispatch;

  /// Finalize pending input records before writing the terminal event.
  final FutureOr<void> Function(String)? finalizeInputs;

  /// Called only after the terminal event was committed successfully.
  final FutureOr<void> Function(String)? onFinished;
  final BindToolDependencies? bindToolDependencies;
  final Iterable<Json> dependencyEvents;
  final List<Json> checkpointCalls;
  final String? Function(Json call)? checkpointTaskRole;
  final Map<String, Json> completedCalls;
  final Json? toolCheckpoint;
  final List<String>? externalWakeIds;
  final bool resumed, batchCheckpointAudit;
  final Json Function(String, String, Object)? saveContinuation;
  final Future<Json?> Function(Json)? respond;
  final DateTime? deadline;
  final Duration? questionTimeout;
  final int? stallRepeat;
  final ContextPlanner? planner;
  final Future<void> Function()? commitDependencies;
  final void Function()? checkAuthority;

  /// Refresh host authority immediately before a provider operation.
  final void Function()? beforeModelDispatch;
  final BudgetLedger? ledger;
  final int outputReserve;

  /// Fixed instruction tokens for a client without native input counting.
  final int instructionTokenEstimate;
  final DateTime Function() now;
  final int? maxTurns;
  final Map<String, Tool> _tools;
  final String? parentRunId;
  final Json approvalContext;
  late Map<String, Json> _schemas = modelSchemas(_tools, policy?.role);
  Map<String, Json> _snapshotSchemas() {
    final gate = policy;
    if (gate is ModelToolPolicy && (gate as ModelToolPolicy).filterModelTools) {
      final visibility = gate as ModelToolPolicy;
      return modelSchemas({
        for (final entry in _tools.entries)
          if (visibility.mayAdvertise(entry.key, entry.value))
            entry.key: entry.value,
      }, gate?.role);
    }
    return modelSchemas(_tools, gate?.role);
  }

  List<Json> get _inventory => List.unmodifiable([
    for (final entry in _schemas.entries)
      Map<String, dynamic>.unmodifiable({
        'id': entry.key,
        'effect': _tools[entry.key]!.metaFor(entry.key).sideEffect.name,
        'inputSchema': entry.value,
      }),
  ]);
  final void Function(Json)? observe;
  final Cancellation cancellation;
  final Future<bool> Function(Json)? approve;
  Run({
    Cancellation? cancellation,
    this.requestId,
    this.history = const [],
    this.policy,
    this.decide,
    this.decideWithReason,
    this.shutdown,
    this.onPause,
    this.beforeEffect,
    this.afterEffect,
    this.approve,
    required this.log,
    this.model,
    this.client,
    this.modelIdentity,
    this.steering,
    this.onDelta,
    this.onThinkingDelta,
    this.logDeltas = true,
    this.hooks,
    this.validateAnswer,
    this.outputSchema,
    this.maxOutputRepairs = 2,
    this.preferNativeOutput = true,
    this.nonInteractive = false,
    this.pauseOnUnansweredQuestion = true,
    this.strictLimits = false,
    Map<String, Tool> tools = const {},
    this.pendingInputs,
    this.inputReceipt,
    this.fileRoot,
    this.taskMetered,
    this.beforeTaskDispatch,
    this.bindTaskDispatch,
    this.finalizeInputs,
    this.onFinished,
    this.bindToolDependencies,
    this.dependencyEvents = const [],
    this.checkpointCalls = const [],
    this.checkpointTaskRole,
    this.completedCalls = const {},
    this.toolCheckpoint,
    this.externalWakeIds,
    this.resumed = false,
    this.batchCheckpointAudit = false,
    this.saveContinuation,
    this.respond,
    this.deadline,
    this.questionTimeout,
    this.stallRepeat,
    this.planner,
    this.commitDependencies,
    this.checkAuthority,
    this.beforeModelDispatch,
    this.ledger,
    this.outputReserve = 8192,
    this.instructionTokenEstimate = 0,
    DateTime Function()? clock,
    this.maxTurns,
    this.redactInputEvidence,
    this.evidenceCredentials,
    this.redactCredentialEvidence,
    this.redactScalar,
    this.parentRunId,
    this.approvalContext = const {},
    this.observe,
  }) : now = clock ?? DateTime.now,
       cancellation = cancellation ?? Cancellation(),
       _tools = Map.fromEntries(
         tools.entries.where(
           (e) => e.value.metaFor(e.key).visibility == ToolVisibility.model,
         ),
       ) {
    if ((model == null) == (client == null))
      throw ArgumentError('Supply exactly one model or client');
    if (maxTurns != null && maxTurns! < 1)
      throw ArgumentError.value(maxTurns, 'maxTurns', 'Must be positive');
    if (maxOutputRepairs < 0)
      throw ArgumentError.value(maxOutputRepairs, 'maxOutputRepairs');
    if (outputSchema != null && validateAnswer != null)
      throw ArgumentError('Supply outputSchema or validateAnswer');
  }
  Future<String> execute(
    String message, {
    String? runId,
    List<ImageContent> images = const [],
    ApprovalCoordinator? approvals,
    bool externalApprovals = false,
    Duration approvalTtl = const Duration(minutes: 15),
  }) async {
    final pending = log is BufferedEventLog ? log as BufferedEventLog : null;
    final notifications = <Json>[];
    Future<void> commit() async {
      try {
        if (commitDependencies != null) await commitDependencies!();
        await pending?.flush();
      } catch (e, stack) {
        throw _JournalFailure(e, stack);
      }
      final ready = notifications.toList();
      notifications.clear();
      for (final event in ready) {
        observe?.call(event);
      }
    }

    try {
      final outcome = await _execute(
        message,
        runId,
        images,
        approvals,
        externalApprovals,
        approvalTtl,
        pending,
        notifications,
        commit,
      );
      if (pending != null || commitDependencies != null) await commit();
      if (outcome != 'paused') await onFinished?.call(outcome);
      return outcome;
    } on _JournalFailure catch (error) {
      Error.throwWithStackTrace(error.cause, error.stack);
    }
  }

  Future<String> _execute(
    String message,
    String? runId,
    List<ImageContent> images,
    ApprovalCoordinator? approvals,
    bool externalApprovals,
    Duration approvalTtl,
    BufferedEventLog? pending,
    List<Json> notifications,
    Future<void> Function() commit,
  ) async {
    bool expired() => deadline != null && !now().isBefore(deadline!);
    final blocks = [for (final image in images) image.toJson()];
    runId ??= newId();
    final dependencies = _ToolDependencies(
      log.sessionId,
      runId,
      dependencyEvents,
    );
    final evidenceSecrets = evidenceCredentials ?? <String>{};
    final modelSecrets = switch (client) {
      final ModelCredentialSource source => source.credentialValues.toSet(),
      _ => <String>{},
    };
    evidenceSecrets.addAll(modelSecrets);
    var mcp = _tools['mcp_invoke'];
    var protectedTurn = false;
    bool known(String value) =>
        evidenceSecrets.any(value.contains) ||
        (redactCredentialEvidence?.call(value) ?? value) != value;
    bool knownScalar(Object? value) =>
        matchesCredentialScalar(value, evidenceSecrets) ||
        redactScalar?.call(value) == true ||
        (value is num || value is bool) && known('$value');
    void rememberSecret(String secret) {
      evidenceSecrets.add(secret);
      protectedTurn = true;
    }

    String protectedText(String text) {
      if (isCredentialText(text)) {
        rememberSecret(text);
        evidenceSecrets.addAll(credentialValuesInText(text));
        return redactedCredential;
      }
      if (known(text)) protectedTurn = true;
      return maskKnownCredentials(
        redactCredentialEvidence?.call(text) ?? text,
        evidenceSecrets,
      );
    }

    String inputEvidence(String text) {
      final evidence = redactInputEvidence?.call(text, rememberSecret) ?? text;
      if (evidence != text) protectedTurn = true;
      return mcp == null && evidenceSecrets.isEmpty
          ? evidence
          : protectedText(evidence);
    }

    Set<String> displaySecrets() {
      final values = {...evidenceSecrets};
      for (final secret in evidenceSecrets) {
        final encoded = jsonEncode(secret);
        values.add(encoded.substring(1, encoded.length - 1));
      }
      return values;
    }

    Json evidence(Json event) => withEvidenceSnapshot(() {
      evidenceSecrets.addAll(mcp?.credentialValues?.call() ?? const []);
      final sanitized = redactMcpEvidence(
        event,
        known: known,
        knownScalar: knownScalar,
        found: rememberSecret,
      );
      final proseSecrets = displaySecrets();
      for (final field in [
        'message',
        'text',
        'content',
        'answer',
        'feedback',
      ]) {
        final value = sanitized[field];
        if (value is! String) continue;
        sanitized[field] = field == 'feedback'
            ? protectedText(value)
            : maskKnownCredentials(value, proseSecrets);
      }
      if (sanitized['responseModel'] case final String name) {
        sanitized['responseModel'] = protectedText(name);
      }
      final bound =
          bindToolDependencies != null || dependencies._calls.isNotEmpty;
      if (modelSecrets.isNotEmpty || bound) {
        void maskProviderFields(Json row) {
          for (final field in ['providerId', 'name', 'rawStopReason']) {
            if (row[field] case final String value
                when modelSecrets.any(value.contains) ||
                    bound && (known(value) || isCredentialText(value))) {
              row[field] = bound
                  ? protectedText(value)
                  : maskKnownCredentials(value, modelSecrets);
              if (field == 'providerId' || field == 'name') {
                row['argumentsRedacted'] = true;
              }
            }
          }
          for (final field in ['calls', 'toolCalls', 'remainingCalls']) {
            if (row[field] case final List calls) {
              for (final call in calls.whereType<Json>()) {
                maskProviderFields(call);
              }
            }
          }
          for (final field in ['checkpoint', 'next']) {
            if (row[field] case final Json nested) maskProviderFields(nested);
          }
        }

        maskProviderFields(sanitized);
      }
      final result = sanitized['result'];
      if (result is Json && result['feedback'] is String) {
        result['feedback'] = protectedText(result['feedback']);
      }
      if (isMcpInvocation(event['name']) && result is Json) {
        sanitized['result'] = protectMcpCompaction(
          result,
          evidenceSecrets,
          redact: redactCredentialEvidence,
        );
      }
      if (proseSecrets.isNotEmpty ||
          redactScalar != null ||
          redactCredentialEvidence != null) {
        maskToolEvidence(
          sanitized,
          proseSecrets,
          redact: redactCredentialEvidence,
          knownScalar: knownScalar,
        );
      }
      return sanitized;
    });

    void emit(
      String type, [
      Json data = const {},
      CheckpointAuditLog? auditLog,
    ]) {
      final event = {
        'schemaVersion': 1,
        if (parentRunId != null) 'parentRunId': parentRunId,
        'sessionId': log.sessionId,
        'runId': runId,
        'sequence': log.length + 1,
        'type': type,
        if ([
          'jobSpawned',
          'jobProgress',
          'jobFinished',
          'policyEvaluated',
          'effectPreviewed',
        ].contains(type))
          'at': DateTime.now().toUtc().toIso8601String(),
        ...data,
      };
      final safe = evidence(event);
      try {
        if (auditLog == null) {
          log.append(safe);
        } else {
          auditLog.appendCheckpointAudit(safe);
        }
      } catch (e, stack) {
        throw _JournalFailure(e, stack);
      }
      if (type == 'toolFinished') dependencies.record(safe);
      if (observe == null) return;
      // Observers and approvers can edit their copy without changing
      // execution, the persisted event, or each other's view.
      final notification = jsonDecode(jsonEncode(safe)) as Json;
      if (log case final CommitNotifications committed) {
        committed.afterCommit(() => observe!(notification));
      } else if (pending == null) {
        observe!(notification);
      } else {
        notifications.add(notification);
      }
    }

    Json hookEvent(String type, [Json data = const {}]) {
      final row = {
        'type': type,
        'sessionId': log.sessionId,
        'runId': runId,
        ...data,
      };
      return _freeze(modelSecrets.isEmpty ? row : evidence(row)) as Json;
    }

    Future<void> notify(HookObserver? observer, String type, Json data) async {
      if (observer == null) return;
      try {
        await observer(hookEvent(type, data), cancellation);
      } catch (_) {
        emit('hookFailed', {'hook': type});
      }
    }

    Future<void> endHooks(Json outcome) async {
      await notify(hooks?.onTurnFinished, 'turnFinished', outcome);
      await notify(hooks?.onTaskStateChanged, 'taskStateChanged', outcome);
    }

    Future<HookDecision> guard(
      HookGuard callback,
      String type,
      Json data,
    ) async {
      try {
        return await callback(hookEvent(type, data), cancellation);
      } catch (_) {
        emit('hookFailed', {'hook': type});
        return const HookDecision.deny('Hook failed.');
      }
    }

    bool authorityCurrent() {
      try {
        checkAuthority?.call();
        return true;
      } catch (_) {
        cancellation.cancel();
        return false;
      }
    }

    Future<String> finish(String status, [Json details = const {}]) async {
      await shutdown?.call();
      // A file log writes immediately, and closing a buffered log drains it.
      // Settle the separate tree ledger before even staging a terminal row.
      if (commitDependencies != null) await commit();
      if (!authorityCurrent() || cancellation.cancelled) {
        status = 'cancelled';
        details = const {};
      }
      // Once terminal observers see an outcome, every consumer must see the
      // same status even if a signal interrupts observer cleanup.
      if (finalizeInputs != null) await finalizeInputs!(status);
      if (!authorityCurrent()) {
        status = 'cancelled';
        details = const {};
      }
      final outcome = {'status': status, ...details};
      if (outcome['answer'] case final String answer
          when evidenceSecrets.isNotEmpty) {
        outcome['answer'] = maskKnownCredentials(answer, displaySecrets());
      }
      emit('runFinished', outcome);
      if (hooks != null) {
        if (pending != null || commitDependencies != null) await commit();
        if (authorityCurrent()) await endHooks(outcome);
      }
      return status;
    }

    Future<String> pause(
      String reason, {
      Json next = const {'kind': 'modelRequest'},
      Json details = const {},
    }) async {
      if (nonInteractive && reason != 'awaitingTasks')
        return finish('failed', {'reason': reason, ...details});
      await (onPause ?? shutdown)?.call();
      if (commitDependencies != null) await commit();
      if (cancellation.cancelled) {
        if (finalizeInputs != null) await finalizeInputs!('cancelled');
        const outcome = {'status': 'cancelled'};
        emit('runFinished', outcome);
        if (hooks != null) {
          if (pending != null || commitDependencies != null) await commit();
          await endHooks(outcome);
        }
        return 'cancelled';
      }
      final calls = (next['calls'] ?? next['remainingCalls']) as List?;
      final admitted = admittedWaitCallId(details['taskWait']);
      final roleBindings = <String, String>{
        for (final call in (calls ?? const []).whereType<Json>())
          if (call['toolCallId'] case final String id when id != admitted)
            if (checkpointTaskRole?.call(call) case final String binding)
              id: binding,
      };
      emit('runPaused', {
        'reason': reason,
        ...details,
        'checkpoint': {
          'next': next,
          if (roleBindings.isNotEmpty) 'taskRoleBindings': roleBindings,
        },
      });
      if (hooks != null) {
        if (pending != null || commitDependencies != null) await commit();
        await endHooks({'status': 'paused', 'reason': reason});
      }
      return 'paused';
    }

    String? lastFingerprint;
    final schema = outputSchema;
    final nativeSchema = schema?.document;
    var useNativeOutput =
        preferNativeOutput &&
        nativeSchema is Json &&
        client is StructuredModelClient;
    var outputRepairs = 0;
    final restoredToolResults =
        schema == null || !resumed && checkpointCalls.isEmpty
        ? const <Json>[]
        : this.history.where((row) => row['role'] == 'tool').toList();
    final dispatchedProviderIds = <String>{
      for (final row in restoredToolResults)
        if (row['providerId'] case final String id) id,
    };
    String? repairFeedback;

    bool repairOutput(String feedback) {
      if (outputRepairs >= maxOutputRepairs ||
          cancellation.cancelled ||
          expired())
        return false;
      outputRepairs++;
      useNativeOutput = false;
      repairFeedback = feedback;
      return true;
    }

    String? budgetOverrun() {
      if (!strictLimits) return null;
      if (ledger?.costOverrun == true) return 'costBudget';
      if (schema != null && ledger?.tokenOverrun == true) return 'tokenBudget';
      return null;
    }

    var repeats = 0, attempt = 1;
    var forceReduce = false;
    ContinuationRecovery? recovery;
    final history = <Json>[
      ...this.history,
      if (!resumed)
        {
          'role': 'user',
          'text': message,
          if (blocks.isNotEmpty) 'images': blocks,
        },
    ];
    if (resumed) {
      emit('runResumed', {
        if (fileRoot != null) 'fileRoot': fileRoot,
        if (taskMetered != null) 'taskMetered': taskMetered,
        'requestId': requestId,
        if (externalWakeIds != null) 'externalWakeIds': externalWakeIds,
      });
    } else {
      evidenceSecrets.addAll(mcp?.credentialValues?.call() ?? const []);
      final messageEvidence = inputEvidence(message);
      if (inputReceipt?['inputTextSha256'] != null) protectedTurn = true;
      emit('runStarted', {
        if (fileRoot != null) 'fileRoot': fileRoot,
        if (taskMetered != null) 'taskMetered': taskMetered,
        'message': inputReceipt?['inputTextSha256'] == null
            ? messageEvidence
            : inputReceipt!['text'],
        if (blocks.isNotEmpty) 'images': blocks,
        if (requestId != null)
          'requestInputSha256': requestInputDigest(message, images),
        if (inputReceipt != null) ...{
          for (final k in ['inputId', 'kind', 'origin']) k: inputReceipt![k],
        },
        if (requestId != null) 'requestId': requestId,
      });
    }
    if (!resumed && policy != null) emit('configSnapshot', policy!.snapshot());
    if (pending != null || commitDependencies != null) await commit();
    if (hooks?.beforeTurn case final callback?) {
      final decision = await guard(callback, 'beforeTurn', {
        'resumed': resumed,
      });
      if (cancellation.cancelled) return finish('cancelled');
      if (decision.action != HookAction.allow) {
        return finish('denied', {
          'reason': 'hookDenied',
          if (decision.reason case final reason?)
            'detail': protectedText(reason),
        });
      }
    }
    if (hooks?.onTaskStateChanged case final callback?) {
      await notify(callback, 'taskStateChanged', {'status': 'running'});
    }

    Future<String> pauseToolCalls(
      String reason,
      List<Json> remaining, {
      Json? waiting,
    }) {
      if (remaining.isEmpty) return pause(reason);
      return pause(
        reason,
        details: waiting == null ? const {} : {'taskWait': waiting},
        next: {
          'kind': 'toolCalls',
          'calls': remaining,
          'toolCallIds': [for (final call in remaining) call['toolCallId']],
        },
      );
    }

    void addToolResult(Json call, Json result) {
      final message = {'role': 'tool', ...call, 'result': result};
      history.add(
        dependencies.tracks(call['toolCallId']) ? evidence(message) : message,
      );
    }

    Future<String?> dispatch(List<Json> calls) async {
      var revise = false, stalled = false;
      for (final (index, proposedCall) in calls.indexed) {
        var call = proposedCall;
        final id = call['toolCallId'] as String;
        final revising =
            revise ||
            identical(calls, checkpointCalls) && dependencies.revises(id);
        final waiting = toolCheckpoint?['toolCallId'] == call['toolCallId']
            ? toolCheckpoint
            : null;
        if (revising || steering?.inputId != null) {
          final result = {
            'status': 'skipped',
            'reason': revising ? 'approvalDenied' : 'steered',
          };
          emit('toolFinished', {...call, 'result': result});
          addToolResult(call, result);
          continue;
        }
        if (dependencies.skip(id) case final result?) {
          final name = _tools.containsKey(call['name'])
              ? call['name']
              : 'unknown';
          emit('toolFinished', {
            'toolCallId': id,
            'name': name,
            'result': result,
          });
          addToolResult({
            'toolCallId': id,
            'name': name,
            'providerId': call['providerId'],
          }, result);
          continue;
        }
        if (identical(calls, checkpointCalls) &&
            completedCalls.containsKey(call['toolCallId'])) {
          final result = completedCalls[call['toolCallId']]!;
          emit('toolFinished', {...call, 'result': result, 'recovered': true});
          addToolResult(call, result);
          continue;
        }
        Future<String> pauseCalls(String reason, {bool completed = false}) =>
            pauseToolCalls(
              reason,
              dependencies.tracks(id) && !completed
                  ? [call, ...calls.skip(index + 1)]
                  : calls.sublist(index + (completed ? 1 : 0)),
              waiting: completed ? null : waiting,
            );

        final exhausted = ledger?.exhausted;
        if (deadline != null && !now().isBefore(deadline!))
          return await pauseCalls('deadline');
        if (exhausted != null) {
          return strictLimits
              ? finish('incomplete', {'reason': exhausted, 'limit': exhausted})
              : pauseCalls(exhausted);
        }
        // Keep the effective request that the user saw, including any
        // hook edits or observed file version, across repeated interruptions.
        final previousApproval = dependencies.approvals[id];
        if (previousApproval != null) {
          call = {
            ...call,
            'arguments': previousApproval['arguments'],
            if (previousApproval['argumentsRedacted'] == true)
              'argumentsRedacted': true,
          };
        }
        var arguments = call['arguments'] as Json;
        // The resume is already durable. Group the read-only policy audit
        // until prepare/execute, or until an approval or result is recorded.
        final auditLog = switch (log) {
          final CheckpointAuditLog journal
              when batchCheckpointAudit &&
                  resumed &&
                  hooks == null &&
                  toolCheckpoint?['hostResume'] is Json &&
                  toolCheckpoint?['toolCallId'] == call['toolCallId'] =>
            journal,
          _ => null,
        };
        void audit(String type, Json data) => emit(type, data, auditLog);
        audit('toolProposed', {
          ...call,
          if (policy != null && _tools[call['name']] != null)
            'tool': _tools[call['name']]!.metaFor(call['name']).toJson(),
        });
        final tool = _tools[call['name']];
        Json result = {'status': 'unavailable'};
        var unknownEffect = false, started = false;
        var modifiedByHook =
            previousApproval != null &&
            digest(dependencies._calls[id]!.arguments) != digest(arguments);
        bool startedEffect() =>
            started &&
            (const {
                  'write_file',
                  'edit_file',
                  'delete_file',
                }.contains(call['name']) ||
                tool!.metaFor(call['name']).sideEffect != SideEffect.read);
        if (tool != null) {
          try {
            if (call['argumentsRedacted'] == true) {
              throw ToolFailure('protectedArgumentsUnavailable');
            }
            final error = call['argumentsError'];
            if (error != null)
              throw ToolFailure('invalidArguments', {
                'detail': error['code'] == 'invalidJson'
                    ? 'Arguments are not valid JSON'
                    : 'Arguments must be a JSON object',
                if (error['raw'] case final String raw) 'rawArguments': raw,
              });
            if (client != null) {
              final errors = schemaErrors(tool.schema, arguments);
              if (errors.isNotEmpty)
                throw ToolFailure('invalidArguments', {'errors': errors});
            }
            final resolveVersion = tool.resolveExpectedVersion;
            void bindVersion() {
              if (resolveVersion != null &&
                  !arguments.containsKey('expectedVersion')) {
                arguments = {
                  ...arguments,
                  'expectedVersion': resolveVersion(arguments),
                };
                call = {...call, 'arguments': arguments};
              }
            }

            bindVersion();
            final gate = policy;
            final name = call['name'] as String;
            if (tool.resolveCapability != null && gate == null) {
              throw ToolFailure('capabilityPolicyRequired');
            }
            Json? decidePhase(String phase) {
              try {
                return gate?.decision(name, tool, arguments);
              } on ToolFailure catch (e) {
                audit('policyEvaluated', {
                  ...call,
                  'phase': phase,
                  'verdict': 'deny',
                  'deciding': {'code': e.reason},
                });
                if (phase == 'hookModification') {
                  throw PolicyDenied({
                    'reason': 'hookPolicyRejected',
                    'code': e.reason,
                  });
                }
                if (nonInteractive &&
                    const {
                      'outsideWorkspace',
                      'blockedEnv',
                      'roleDenied',
                    }.contains(e.reason)) {
                  throw PolicyDenied({'reason': e.reason});
                }
                rethrow;
              }
            }

            Json? resource;
            if (gate is RefreshablePolicy)
              await (gate as RefreshablePolicy).refresh(name, arguments);
            var proposal = decidePhase('proposal');
            if (proposal?['verdict'] != 'deny' &&
                hooks?.beforeToolCall != null) {
              if (pending != null || commitDependencies != null) await commit();
              final decision = await guard(
                hooks!.beforeToolCall!,
                'beforeToolCall',
                call,
              );
              if (cancellation.cancelled) throw ToolFailure('cancelled');
              if (decision.action == HookAction.deny) {
                throw PolicyDenied({
                  'reason': 'hookDenied',
                  if (decision.reason case final reason?)
                    'detail': protectedText(reason),
                });
              }
              if (decision.action == HookAction.modify) {
                final modified = _freeze(decision.arguments) as Json;
                final original = arguments;
                if (identical(calls, checkpointCalls) &&
                    name == 'task_dispatch' &&
                    original['target'] != modified['target'] &&
                    checkpointTaskRole?.call(call) !=
                        checkpointTaskRole?.call({
                          ...call,
                          'arguments': modified,
                        })) {
                  throw PolicyDenied({
                    'reason': 'taskResumeMismatch',
                    'executed': false,
                  });
                }
                if (waiting != null &&
                    switch (name) {
                      'task_wait' => !sameTaskWait(waiting, modified),
                      'task_dispatch' => digest(modified) != digest(original),
                      _ => false,
                    }) {
                  throw PolicyDenied({
                    'reason': 'taskResumeMismatch',
                    'executed': false,
                  });
                }
                final baseline = proposal;
                arguments = modified;
                call = {...call, 'arguments': arguments};
                try {
                  bindVersion();
                  if (schemaErrors(tool.schema, arguments).isNotEmpty) {
                    throw PolicyDenied({'reason': 'invalidHookArguments'});
                  }
                  if (gate is RefreshablePolicy)
                    await (gate as RefreshablePolicy).refresh(name, arguments);
                  proposal = decidePhase('hookModification');
                  if (_elevatesHookCall(
                    original,
                    arguments,
                    baseline,
                    proposal,
                  )) {
                    throw PolicyDenied({'reason': 'hookPolicyElevation'});
                  }
                  modifiedByHook =
                      modifiedByHook ||
                      jsonEncode(original) != jsonEncode(arguments);
                } on ToolFailure catch (failure) {
                  throw PolicyDenied({
                    'reason': 'hookPolicyRejected',
                    'code': failure.reason,
                  });
                }
              }
            }
            // Durable grants must store the exact resource they authorize.
            // A protected path may be used once but never copied to a rule.
            bool sensitive(Object? value) => switch (value) {
              String text => known(text),
              Map fields => fields.entries.any(
                (e) => sensitive(e.key) || sensitive(e.value),
              ),
              List items => items.any(sensitive),
              _ => knownScalar(value),
            };
            bool protectedScope() =>
                proposal != null &&
                (sensitive(proposal['resource']) ||
                    proposal.containsKey('offeredScope') &&
                        sensitive(proposal['offeredScope']));
            final onceOnly = protectedScope();
            if (onceOnly) {
              proposal = {
                ...proposal!,
                'offers': ['once'],
              }..remove('offeredScope');
            }
            final binding = proposal == null
                ? null
                : {
                    'fingerprint': proposal['fingerprint'],
                    'permissionMode': proposal['permissionMode'],
                    'basis': proposal['verdict'] == 'ask'
                        ? 'human'
                        : proposal['deciding']['code'],
                    'sessionSequence': log.length,
                    'ruleRevision': proposal['ruleRevision'],
                    for (final key in ['ruleId', 'grantId'])
                      if (proposal['deciding'][key] != null)
                        key: proposal['deciding'][key],
                  };
            if (proposal != null)
              audit('policyEvaluated', {
                'binding': binding,
                ...call,
                ...proposal,
                'phase': 'proposal',
              });
            if (proposal?['verdict'] == 'deny') {
              throw PolicyDenied({
                'reason': 'policy',
                ...proposal!['deciding'],
              });
            }
            if (previousApproval != null &&
                (previousApproval['fingerprint'] != proposal?['fingerprint'] ||
                    digest(previousApproval['arguments']) !=
                        digest(arguments))) {
              throw PolicyDenied({
                'reason': 'stale',
                'cause': 'fingerprintChanged',
              });
            }
            final diff = tool.diff?.call(arguments);
            final ask =
                previousApproval != null ||
                (proposal == null
                    ? diff != null
                    : proposal['verdict'] == 'ask');
            var allowed = true;
            Json denial = const {};
            Json saved = {};
            if (ask) {
              final offers = (gate?.offers(proposal!) ?? ['once'])
                  .where(
                    (grant) =>
                        grant == 'once' ||
                        previousApproval == null &&
                            !onceOnly &&
                            !protectedScope(),
                  )
                  .toList(growable: false);
              final remainingEditPaths = <String>{
                if (diff != null && arguments['path'] is String)
                  for (final pending in calls.skip(index + 1))
                    if ([
                          'edit_file',
                          'write_file',
                          'delete_file',
                        ].contains(pending['name']) &&
                        pending['arguments']['path'] is String &&
                        pending['arguments']['path'] != arguments['path'])
                      pending['arguments']['path'] as String,
              };
              final request = {
                ...call,
                ...approvalContext,
                if (remainingEditPaths.isNotEmpty)
                  'remainingEditPaths': remainingEditPaths.toList(),
                'runId': runId,
                if (diff != null) 'diff': diff,
                if (approvals != null && gate == null) 'offers': offers,
                if (gate != null) ...{
                  'offers': offers,
                  'role': gate.role,
                  'binding': binding,
                  if (name == 'run_command' || name == 'run_shell')
                    'command': proposal?['resource'],
                  ...proposal!,
                  if (previousApproval != null) 'offers': offers,
                },
              }..remove('taskRoleBinding');
              void recordApproval(Json visible) {
                emit('approvalRequested', {
                  ...visible,
                  if (checkpointTaskRole?.call(call) case final String binding)
                    'taskRoleBinding': binding,
                });
              }

              Future<ApprovalDecision> answerLocally(Json request) {
                final proposal = modelSecrets.isEmpty
                    ? jsonDecode(jsonEncode(request)) as Json
                    : evidence(request);
                return decideWithReason?.call(proposal) ??
                    (decide?.call(proposal) ??
                            (approve?.call(proposal) ?? Future.value(false))
                                .then((yes) => yes ? 'once' : 'deny'))
                        .then(ApprovalDecision.new);
              }

              ApprovalRequest? ticket;
              final ApprovalDecision answer;
              if (approvals == null) {
                recordApproval(request);
                if (pending != null || commitDependencies != null)
                  await commit();
                final interrupted = Completer<ApprovalDecision?>();
                void interrupt(ApprovalDecision? decision) {
                  if (!interrupted.isCompleted) interrupted.complete(decision);
                }

                final stop = cancellation.onCancel(
                  () => interrupt(const ApprovalDecision('deny')),
                );
                final remaining = deadline?.difference(now());
                final timer = remaining == null
                    ? null
                    : Timer(remaining, () => interrupt(null));
                try {
                  final decision = await Future.any([
                    answerLocally(request),
                    interrupted.future,
                  ]);
                  if (decision == null) return await pauseCalls('deadline');
                  answer = decision;
                } finally {
                  timer?.cancel();
                  stop();
                }
              } else {
                final timeout = now().add(approvalTtl);
                final expiresAt =
                    deadline != null && deadline!.isBefore(timeout)
                    ? deadline!
                    : timeout;
                final approval = ticket = approvals.open(
                  origin: (
                    sessionId: log.sessionId,
                    runId: runId!,
                    toolCallId: call['toolCallId'] as String,
                  ),
                  payload: request,
                  offers: offers.cast<String>(),
                  expiresAt: expiresAt,
                );
                final stop = cancellation.onCancel(
                  () => approvals.cancel(approval),
                );
                final visible = {...request, ...approval.envelope};
                try {
                  recordApproval(visible);
                  if (pending != null || commitDependencies != null)
                    await commit();
                  final response = !externalApprovals
                      ? Future.sync(() => answerLocally(visible)).then((
                          decision,
                        ) {
                          approvals.submit(
                            approvalId: approval.approvalId,
                            payloadDigest: approval.payloadDigest,
                            origin: approval.origin,
                            response: (
                              grant: offers.contains(decision.grant)
                                  ? decision.grant
                                  : 'deny',
                              reason: decision.reason,
                            ),
                          );
                          return approval.result;
                        })
                      : null;
                  final decision = response == null
                      ? await approval.result
                      : await Future.any([approval.result, response]);
                  answer = ApprovalDecision(
                    decision?.grant ?? 'deny',
                    reason: decision?.reason,
                  );
                } finally {
                  stop();
                  if (approval.status == ApprovalStatus.pending) {
                    approvals.cancel(approval);
                  }
                }
              }
              if (!cancellation.cancelled &&
                  deadline != null &&
                  !now().isBefore(deadline!))
                return await pauseCalls('deadline');
              if (dependencies.tracks(id) &&
                  !cancellation.cancelled &&
                  (ticket?.status == ApprovalStatus.expired ||
                      ticket?.status == ApprovalStatus.cancelled)) {
                return await pauseCalls('awaitingApproval');
              }
              allowed =
                  offers.contains(answer.grant) &&
                  (answer.grant == 'once' || !onceOnly && !protectedScope());
              if (!cancellation.cancelled) {
                final reason = answer.reason?.trim();
                if (!allowed && decideWithReason != null) {
                  revise = !dependencies.selective(id);
                  denial = reason == null || reason.isEmpty
                      ? {'reason': 'userDeniedWithoutReason'}
                      : {'feedback': reason};
                }
                final operation =
                    allowed &&
                        gate is WorkspaceGrantPolicy &&
                        answer.grant == 'workspace'
                    ? newId()
                    : null;
                if (operation != null) {
                  final binding = await (gate as WorkspaceGrantPolicy)
                      .grantBinding(name, proposal!, {
                        ...call,
                        'sessionId': log.sessionId,
                      });
                  emit('workspaceGrantRequested', {
                    ...binding,
                    ...call,
                    ...approvalContext,
                    'approved': true,
                    'grant': 'workspace',
                    'operationId': operation,
                  });
                  try {
                    auditLog?.syncCheckpointAudit();
                  } catch (e, stack) {
                    throw _JournalFailure(e, stack);
                  }
                  if (pending != null || commitDependencies != null)
                    await commit();
                  // The input receiver can discover a protected value while
                  // resolving the authority or committing the grant intent.
                  if (protectedScope()) {
                    allowed = false;
                    revise = true;
                    denial = {'reason': 'protectedScope'};
                    emit('workspaceGrantAborted', {
                      'operationId': operation,
                      'toolCallId': call['toolCallId'],
                      ...denial,
                    });
                  } else {
                    if (cancellation.cancelled) throw ToolFailure('cancelled');
                    if (expired()) return await pauseCalls('deadline');
                  }
                }
                if (allowed && gate != null) {
                  try {
                    if (operation != null) steering?.committingGrant = true;
                    saved = await gate.persist(answer.grant, name, proposal!, {
                      ...call,
                      'sessionId': log.sessionId,
                      if (operation != null) 'operationId': operation,
                    });
                  } on ToolFailure {
                    rethrow;
                  } on HostFailure {
                    rethrow;
                  } catch (e) {
                    throw HostFailure('grant', e);
                  } finally {
                    if (operation != null) steering?.committingGrant = false;
                  }
                }
                emit('approvalDecided', {
                  ...call,
                  ...approvalContext,
                  if (ticket != null) ...ticket.envelope,
                  if (ticket != null) 'approvalStatus': ticket.status.name,
                  'approved': allowed,
                  if (revise && dependencies.tracks(id)) 'reviseBatch': true,
                  if (gate != null && allowed) 'grant': answer.grant,
                  ...denial,
                  if (operation != null) 'operationId': operation,
                  ...saved,
                });
                if (operation != null && pending != null) await commit();
              }
            } else if (diff != null && gate != null) {
              emit('effectPreviewed', {
                ...call,
                'diff': diff,
                if (tool.proposedVersion != null)
                  'proposedVersion': tool.proposedVersion!(arguments),
              });
            }
            if (allowed && gate != null) {
              await gate.beforeExecution(call);
              final execution = decidePhase('execution')!;
              resource = execution['resource'];
              final stale = _stale(proposal!, execution, saved, human: ask);
              audit('policyEvaluated', {
                ...call,
                ...execution,
                'phase': 'execution',
                'verdict': stale == null ? 'allow' : 'deny',
                'basis': ask ? 'human' : execution['deciding']['code'],
                if (stale != null) 'stale': {'cause': stale},
              });
              if (stale != null)
                throw PolicyDenied({'reason': 'stale', 'cause': stale});
            }
            if (cancellation.cancelled) {
              result = {'status': 'cancelled'};
            } else if (!allowed) {
              result = {'status': 'denied', ...denial};
            } else {
              if (tool.resolveCapability != null &&
                  (resource?['kind'] != 'capability' ||
                      proposal?['workspace'] is! String)) {
                throw ToolFailure('capabilityBindingRequired');
              }
              tool.validate?.call(arguments);
              Json? answer;
              if (name == 'ask_user' && client != null) {
                if (nonInteractive && respond == null) {
                  throw PolicyDenied({'reason': 'answerRequired'});
                }
                final id = newId(), hostLimit = questionTimeout?.inMilliseconds;
                final requested = arguments['timeoutMs'] as int?;
                final timeout = hostLimit == null
                    ? requested
                    : requested == null
                    ? hostLimit
                    : min(requested, hostLimit);
                final question = {
                  'questionId': id,
                  'toolCallId': call['toolCallId'],
                  ...arguments,
                  if (timeout != null)
                    'expiresAt': now()
                        .toUtc()
                        .add(Duration(milliseconds: timeout))
                        .toIso8601String(),
                };
                emit('questionAsked', question);
                if (pending != null || commitDependencies != null)
                  await commit();
                answer = await respond?.call(question);
                if (answer == null) {
                  if (nonInteractive || !pauseOnUnansweredQuestion) {
                    emit('questionClosed', {
                      'questionId': id,
                      'reason': 'unavailable',
                    });
                    throw PolicyDenied({'reason': 'answerRequired'});
                  }
                  return await pause(
                    'awaitingAnswer',
                    next: {
                      'kind': 'question',
                      'remainingCalls': calls.sublist(index + 1),
                      'questionId': id,
                      'toolCallId': call['toolCallId'],
                    },
                  );
                }
              }
              if (tool.diff != null) beforeEffect?.call(call);
              if (cancellation.cancelled) {
                result = {'status': 'cancelled'};
              } else {
                final command = name == 'run_command' || name == 'run_shell';
                int? remainingTimeout() =>
                    (command || tool.resolveCapability != null) &&
                        deadline != null
                    ? min(
                        command
                            ? arguments['timeoutMs'] as int? ?? 600000
                            : 600000,
                        deadline!.difference(now()).inMilliseconds,
                      )
                    : null;
                final effectiveTimeout = remainingTimeout();
                if (expired() ||
                    effectiveTimeout != null && effectiveTimeout <= 0)
                  return await pauseCalls('deadline');
                ToolContext context() => ToolContext(
                  cancellation,
                  (type, data) =>
                      emit(type, {'toolCallId': call['toolCallId'], ...data}),
                  resource,
                  remainingTimeout(),
                  (
                    sessionId: log.sessionId,
                    runId: runId!,
                    toolCallId: call['toolCallId'] as String,
                    workspace: proposal?['workspace'] as String?,
                    role: gate?.role,
                  ),
                  _inventory,
                  waiting,
                );
                // The previous authorization may predate a slow journal
                // append. Resolve the same resource after the final wait.
                Future<void> refreshAuthority() async {
                  if (gate is WorkspaceGrantPolicy) {
                    await (gate as WorkspaceGrantPolicy).refreshRules();
                  } else if (gate is RefreshablePolicy) {
                    await (gate as RefreshablePolicy).refresh(name, arguments);
                  } else {
                    await gate?.beforeExecution(call);
                  }
                }

                void verifyAuthority() {
                  checkAuthority?.call();
                  final latest = decidePhase('dispatch')!;
                  final stale = _stale(proposal!, latest, saved, human: ask);
                  if (stale != null)
                    throw PolicyDenied({
                      'reason': 'stale',
                      'cause': stale,
                      'executed': false,
                    });
                  resource = latest['resource'];
                }

                if (tool.prepare case final prepare?) {
                  if (name == 'task_dispatch') {
                    final admission = bindTaskDispatch?.call(
                      call['toolCallId'],
                      _freeze(arguments) as Json,
                    );
                    if (admission is Future<void>) await admission;
                    final binding = beforeTaskDispatch?.call(
                      arguments['idempotencyKey'] ?? call['toolCallId'],
                    );
                    if (binding is Future<void>) await binding;
                  }
                  if (name == 'task_dispatch' && arguments['wait'] == true) {
                    emit('taskDispatchRequested', {
                      'toolCallId': call['toolCallId'],
                      if (modifiedByHook) 'arguments': arguments,
                    });
                  }
                  try {
                    auditLog?.syncCheckpointAudit();
                  } catch (e, stack) {
                    throw _JournalFailure(e, stack);
                  }
                  if (pending != null || commitDependencies != null)
                    await commit();
                  if (gate != null && !cancellation.cancelled && !expired()) {
                    await refreshAuthority();
                    verifyAuthority();
                  }
                  if (cancellation.cancelled) throw ToolFailure('cancelled');
                  if (expired()) return await pauseCalls('deadline');
                  checkAuthority?.call();
                  final preparing = prepare(arguments, context());
                  if (preparing is Future<void>) await preparing;
                }
                started = true;
                emit('toolStarted', {
                  if (effectiveTimeout != null)
                    'effectiveTimeoutMs': effectiveTimeout,
                  ...call,
                  if (fileToolNames.contains(name))
                    'localFile': tool.workspaceRoot != null,
                  'sideEffect': tool.metaFor(name).sideEffect.name,
                  if (policy != null &&
                      tool.metaFor(name).sideEffect == SideEffect.write)
                    'expectedVersion': arguments['expectedVersion'] ?? 'absent',
                  if ((policy != null || resolveVersion != null) &&
                      tool.proposedVersion != null)
                    'proposedVersion': tool.proposedVersion!(arguments),
                  if (policy != null && command)
                    'isolation': resource?['isolation'] ?? 'none',
                  if (resource?['kind'] == 'capability') 'capability': resource,
                });
                if (pending != null || commitDependencies != null)
                  await commit();
                if (gate != null && !cancellation.cancelled && !expired()) {
                  await refreshAuthority();
                  verifyAuthority();
                }
                if (cancellation.cancelled) throw ToolFailure('cancelled');
                if (expired() || (remainingTimeout() ?? 1) <= 0) {
                  // Close the attempt, keeping the logical provider call pending.
                  emit('toolAttemptAborted', {...call, 'reason': 'deadline'});
                  return await pauseCalls('deadline');
                }
                checkAuthority?.call();
                result =
                    answer ??
                    (tool.start == null
                        ? tool.execute(arguments)
                        : await tool.start!(arguments, context()));
                if (tool.diff != null) afterEffect?.call(call);
              }
            }
          } on HostFailure {
            rethrow;
          } on _JournalFailure {
            rethrow;
          } on ToolSuspension catch (e) {
            if (dependencies.tracks(id) && startedEffect()) {
              // A suspension after dispatch cannot certify a safe retry.
              return pauseCalls('unknownEffect', completed: true);
            }
            return pause(
              e.reason,
              details: e.details,
              next: {
                'kind': 'toolCalls',
                'calls': [call, ...calls.skip(index + 1)],
                'toolCallIds': [
                  for (final c in calls.skip(index)) c['toolCallId'],
                ],
              },
            );
          } on EffectOutcomeUnknown catch (e) {
            unknownEffect = true;
            result = {'status': 'unknown', 'reason': e.reason};
          } on PolicyDenied catch (e) {
            result = {'status': 'denied', ...e.details};
          } on ToolFailure catch (e) {
            result = cancellation.cancelled
                ? {'status': 'cancelled'}
                : {'status': 'rejected', 'reason': e.reason, ...e.details};
          } on Conflict {
            result = {'status': 'conflict'};
          } catch (e) {
            result = {'status': 'rejected', 'reason': e.toString()};
          }
        }
        if (started && modifiedByHook) {
          // Providers retain the original assistant call and only send the
          // result for the tool message. Bind the effective arguments there too.
          result = {
            ...result,
            'hookModifiedArguments': redactCredentialPayload(
              arguments,
              known: known,
              knownScalar: (value) =>
                  matchesCredentialScalar(value, evidenceSecrets),
              found: rememberSecret,
            ),
          };
        }
        emit('toolFinished', {...call, 'result': result});
        if (pending != null || commitDependencies != null) await commit();
        if (started && hooks?.afterToolCall != null) {
          await notify(hooks!.afterToolCall, 'afterToolCall', {
            ...call,
            'result': result,
          });
        }
        if (dependencies.tracks(id) &&
            result['status'] == 'unknown' &&
            (unknownEffect || startedEffect())) {
          return pauseCalls('unknownEffect', completed: true);
        }
        if (unknownEffect) {
          return finish('failed', {'reason': result['reason']});
        }
        if (cancellation.cancelled) return finish('cancelled');
        if (nonInteractive && result['status'] == 'denied') {
          return finish('denied', {
            'reason': result['reason'] ?? 'approvalRequired',
            if (result['detail'] ?? result['code'] case final detail?)
              'detail': detail,
          });
        }
        addToolResult(call, result);
        if (stallRepeat != null) {
          final fingerprint = jsonEncode([call['name'], arguments, result]);
          repeats = fingerprint == lastFingerprint ? repeats + 1 : 1;
          lastFingerprint = fingerprint;
          if (repeats >= stallRepeat!) {
            // Finish skipping siblings before pausing. A fresh dispatch
            // cannot infer a previous denial or steering interruption.
            if (revise || steering?.inputId != null) {
              stalled = true;
            } else {
              return pauseCalls('stall', completed: true);
            }
          }
        }
      }
      if (stalled) return pause('stall');
      return null;
    }

    Future<void> refreshInventory() async {
      if (cancellation.cancelled || expired()) return;
      try {
        checkAuthority?.call();
        if (policy case final ConnectedToolRegistry registry
            when mcp != null || _tools.containsKey('capability_discover')) {
          final connected = await registry.connectedTools();
          if (connected.isNotEmpty ||
              _tools.values.any((tool) => tool is ConnectedTool)) {
            _tools.removeWhere((_, tool) => tool is ConnectedTool);
            for (final entry in connected.entries) {
              _tools.putIfAbsent(entry.key, () => entry.value);
            }
            mcp = _tools['mcp_invoke'];
            evidenceSecrets.addAll(mcp?.credentialValues?.call() ?? const []);
            _schemas = _snapshotSchemas();
          }
        }
        if (policy case final ModelToolPolicy gate when gate.filterModelTools) {
          await gate.refreshModelToolRules();
          checkAuthority?.call();
          _schemas = _snapshotSchemas();
        }
      } catch (_) {
        if (!cancellation.cancelled && !expired()) rethrow;
      }
    }

    if (checkpointCalls.isNotEmpty) {
      await refreshInventory();
      if (cancellation.cancelled) return finish('cancelled');
      if (expired()) {
        return pauseToolCalls(
          'deadline',
          checkpointCalls,
          waiting:
              toolCheckpoint?['toolCallId'] ==
                  checkpointCalls.first['toolCallId']
              ? toolCheckpoint
              : null,
        );
      }
      if (schema != null) {
        final toolCallIds = <String>{
          ...completedCalls.keys,
          for (final result in restoredToolResults)
            if (result['toolCallId'] case final String id) id,
        };
        // Reserve IDs for receipts before checking pending calls, even if a
        // receipt appears later in the batch. Its existing result is reusable.
        for (final call in checkpointCalls) {
          if (call['providerId'] case final String id
              when completedCalls.containsKey(call['toolCallId'])) {
            dispatchedProviderIds.add(id);
          }
        }
        for (final call in checkpointCalls) {
          final id = call['toolCallId'] as String;
          if (completedCalls.containsKey(id)) continue;
          final providerId = call['providerId'] as String?;
          if (!toolCallIds.add(id) ||
              providerId != null && !dispatchedProviderIds.add(providerId)) {
            return finish('failed', {'reason': 'replayedToolCall'});
          }
        }
      }
      // Durable replay already restored the entire assistant message. A
      // standalone Run can instead be given only the checkpoint.
      final assistant = history.where((m) => m['role'] != 'tool').lastOrNull;
      final restored = (assistant?['calls'] as List? ?? const [])
          .map((c) => c['toolCallId'])
          .toSet();
      if (!checkpointCalls.every((c) => restored.contains(c['toolCallId'])))
        history.add({
          'role': 'assistant',
          'calls': checkpointCalls,
          if (checkpointCalls.length == 1) ...checkpointCalls.first,
        });
      final outcome = await dispatch(checkpointCalls);
      if (outcome != null) return outcome;
    }
    for (var turn = 0; maxTurns == null || turn < maxTurns!; turn++) {
      if (cancellation.cancelled) return finish('cancelled');
      await refreshInventory();
      if (cancellation.cancelled) return finish('cancelled');
      if (expired()) return pause('deadline');
      if (pendingInputs != null) {
        final inputs = pendingInputs!();
        for (final input in inputs) {
          final text = input['text'];
          if (text is String) inputEvidence(text);
        }
        history.addAll(inputs);
      }
      if (deadline != null && !now().isBefore(deadline!))
        return pause('deadline');
      if ((schema == null ? null : ledger?.remaining) case final int available
          when available < outputReserve) {
        if (strictLimits) {
          return finish('incomplete', {
            'reason': 'tokenBudget',
            'limit': 'tokenBudget',
          });
        }
        return pause('tokenBudget', details: {'remaining': available});
      }
      final native = client;
      final canRetry =
          schema == null || maxTurns == null || turn + 1 < maxTurns!;
      final attemptId = newId();
      final metadata = <String, dynamic>{
        if (native != null) ...{
          'attemptId': attemptId,
          'attempt': attempt,
          'purpose': 'turn',
          if (recovery != null) 'continuations': {'flattened': true},
          'provider': {'adapter': native.adapter},
          if (modelIdentity?.isNotEmpty == true) 'model': modelIdentity,
        },
      };
      var requestHistory = history;
      if (schema != null) {
        final lastUser = history.lastIndexWhere((row) => row['role'] == 'user');
        final prompt = [
          'Return the final answer as exactly one JSON value, without Markdown.',
          'The final answer must match this JSON Schema: ${schema.json}',
          if (repairFeedback != null)
            'Correct the previous final answer. $repairFeedback',
        ].join('\n');
        requestHistory = [
          ...history,
          if (lastUser < 0) {'role': 'user', 'text': prompt},
        ];
        if (lastUser >= 0) {
          final row = history[lastUser];
          requestHistory[lastUser] = {
            ...row,
            'text': '${row['text'] ?? ''}\n\n$prompt',
          };
        }
      }
      var view = requestHistory;
      try {
        if (planner != null)
          view = await planner!.prepare(
            requestHistory,
            _schemas,
            cancellation,
            force: forceReduce,
            clock: now,
            protectEvidence: (document) => protectMcpCompaction(
              document,
              evidenceSecrets,
              redact: redactCredentialEvidence,
              found: rememberSecret,
            ),
          );
      } on CompactionBudget {
        // The compaction reservation is a soft optimization. Rebuild the
        // current persisted view (including prior summaries and elisions) and
        // let the normal-turn ledger enforce the actual request budget.
        try {
          view = await planner!.prepare(
            requestHistory,
            _schemas,
            cancellation,
            skipCompaction: true,
            protectEvidence: (document) => protectMcpCompaction(
              document,
              evidenceSecrets,
              redact: redactCredentialEvidence,
              found: rememberSecret,
            ),
          );
        } on ContextOverflow catch (overflow) {
          if (strictLimits)
            return finish('incomplete', {
              'reason': 'contextOverflow',
              'limit': 'contextOverflow',
            });
          return pause(
            'contextOverflow',
            details: {
              'detail': {
                'usable': overflow.usable,
                'required': overflow.requiredTokens,
              },
            },
          );
        }
      } on ContextOverflow catch (e) {
        return pause(
          'contextOverflow',
          details: {
            'detail': {'usable': e.usable, 'required': e.requiredTokens},
          },
        );
      }
      if (cancellation.cancelled) return finish('cancelled');
      if (recovery != null) view = recovery.rebuild(view);
      int? counted;
      if (native is TokenCounter) {
        if (pending != null || commitDependencies != null) await commit();
        if (cancellation.cancelled) return finish('cancelled');
        if (expired()) return pause('deadline');
        if (steering?.inputId != null) {
          if (pendingInputs == null) return pause('superseded');
          turn--;
          continue;
        }
        try {
          checkAuthority?.call();
          beforeModelDispatch?.call();
          if (cancellation.cancelled) return await finish('cancelled');
          if (expired()) return await pause('deadline');
          final counter = native as TokenCounter;
          if (schema == null) {
            counted = await counter.countInput(view, _schemas, cancellation);
          } else {
            final countCancel = Cancellation(expired: expired);
            final stop = cancellation.onCancel(countCancel.cancel);
            final remaining = deadline?.difference(now());
            final timer = remaining == null
                ? null
                : Timer(remaining, countCancel.cancel);
            try {
              counted = await Future.any([
                counter.countInput(view, _schemas, countCancel),
                countCancel.signal.then((_) => null),
              ]);
            } finally {
              timer?.cancel();
              stop();
            }
          }
        } on ModelError catch (e) {
          if (cancellation.cancelled) return finish('cancelled');
          if (schema != null && expired()) return pause('deadline');
          return e.retryable
              ? await pause('providerUnavailable')
              : await finish('failed', {'reason': e.kind});
        }
      }
      if (cancellation.cancelled) return finish('cancelled');
      if (schema != null && expired()) return pause('deadline');
      final inputEstimate =
          (counted ??
              (native == null && schema == null
                  ? 0
                  : planner?.calibratedSize(view, _schemas) ??
                        estimate(view, _schemas) + instructionTokenEstimate)) +
          (useNativeOutput ? tokens(schema!.json) : 0);
      if (planner != null && inputEstimate > planner!.usable) {
        if (!forceReduce) {
          forceReduce = true;
          turn--;
          continue;
        }
        return pause('contextOverflow');
      }
      bool reserve() => ledger!.reserve(
        attemptId,
        inputEstimate + outputReserve,
        output: outputReserve,
      );
      bool stopped() => cancellation.cancelled || expired();
      bool? admitted = ledger == null ? true : null;
      while (admitted == null && !stopped()) {
        // A newer turn may have taken over the session while this child
        // waited. Do not wait on its lease if it can now admit us directly.
        final guard = ledger?.shared?.guardReservation;
        final result = guard == null ? reserve() : guard(reserve, stopped);
        admitted = result is Future<bool?> ? await result : result;
        if (admitted == null)
          await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      if (admitted != true) {
        if (cancellation.cancelled) return finish('cancelled');
        if (expired()) return pause('deadline');
        if (strictLimits) {
          final reason = ledger!.shortfall;
          return finish('incomplete', {'reason': reason, 'limit': reason});
        }
        return pause(
          ledger!.shortfall,
          details: {'remaining': ledger!.remaining},
        );
      }
      if (ledger?.shared != null && commitDependencies != null) await commit();
      emit('modelRequested', {
        ...metadata,
        if (native != null)
          'estimate': {
            ...?planner?.parts(view, _schemas),
            'total': inputEstimate,
            'method': counted == null ? 'heuristic' : 'counted',
            'calibration': planner?.calibration ?? 1.0,
            if (planner != null) ...{
              'window': planner!.window,
              'usable': planner!.usable,
              'outputReserve': outputReserve,
              'margin': (planner!.window / 10).ceil(),
            },
          },
      });
      if (pending != null || commitDependencies != null) await commit();
      if (cancellation.cancelled || expired() || steering?.inputId != null) {
        final reason = cancellation.cancelled
            ? 'cancelled'
            : steering?.inputId != null
            ? 'superseded'
            : 'deadline';
        if (native != null)
          emit('modelAttemptAborted', {
            'attemptId': attemptId,
            'reason': reason,
            if (steering?.inputId != null) 'inputId': steering!.inputId,
          });
        ledger?.release(attemptId, reason);
        if (ledger != null && (pending != null || commitDependencies != null))
          await commit();
        if (reason == 'superseded') {
          if (pendingInputs == null) return pause('superseded');
          turn--;
          continue;
        }
        return cancellation.cancelled ? finish('cancelled') : pause('deadline');
      }
      late Reply reply;
      final thinkingDisplay = StreamRedactor(displaySecrets());
      void showThinking(String text) {
        if (text.isEmpty ||
            onThinkingDelta == null ||
            cancellation.cancelled ||
            !authorityCurrent())
          return;
        onThinkingDelta!({
          'type': 'thinkingDelta',
          'ephemeral': true,
          'attemptId': attemptId,
          'text': redactCredentialText(text),
        });
      }

      final assembler = ResponseAssembler(
        onThinking: onThinkingDelta == null
            ? null
            : (text) => showThinking(thinkingDisplay.add(text)),
        onAccounting: (data) =>
            emit('modelUsageReported', {'attemptId': attemptId, ...data}),
        redactArgumentError: (name, raw) {
          // Malformed payloads cannot be screened for credential fields
          // before storing a complete batch or an MCP invocation.
          if (isMcpInvocation(name) || bindToolDependencies != null)
            return null;
          final safe = maskKnownCredentials(
            protectedText(raw),
            displaySecrets(),
          );
          if (safe != raw) protectedTurn = true;
          return safe;
        },
      );
      Json interruptedEvidence({bool estimateMissing = false}) => {
        ...assembler.accounting(partial: true),
        if (estimateMissing && assembler.usage.isEmpty)
          'usage': {
            'inputTokens': inputEstimate,
            'outputTokens': assembler.estimatedOutputTokens,
            'source': 'estimated',
            'partial': true,
          },
        'partial': {'textChars': assembler.text.length},
      };
      final attemptCancel = Cancellation(expired: expired);
      steering?.attempt = attemptCancel;
      if (steering?.inputId != null) attemptCancel.cancel();
      final remainingTime = deadline?.difference(now());
      final timeout = remainingTime == null
          ? null
          : Timer(remainingTime, attemptCancel.cancel);
      final completed = Completer<void>();
      Future.any([completed.future, cancellation.signal]).then((_) {
        if (cancellation.cancelled) attemptCancel.cancel();
      });
      final streaming =
          native is! StreamingMode || (native as StreamingMode).streaming;
      final buffered = StringBuffer();
      final progress = <int, Json>{};
      var deltaIndex = 0;
      Timer? flushTimer;
      void flush() {
        flushTimer?.cancel();
        flushTimer = null;
        if (buffered.isEmpty && progress.isEmpty) return;
        if (!authorityCurrent()) {
          buffered.clear();
          progress.clear();
          return;
        }
        emit('modelOutputDelta', {
          'attemptId': attemptId,
          'index': deltaIndex++,
          'text': buffered.toString(),
          if (progress.isNotEmpty) 'toolCalls': progress.values.toList(),
        });
        buffered.clear();
        progress.clear();
      }

      final display = StreamRedactor(displaySecrets());
      void showDelta(String text) {
        if (text.isEmpty || cancellation.cancelled || !authorityCurrent())
          return;
        onDelta?.call({
          'type': 'textDelta',
          'ephemeral': true,
          'attemptId': attemptId,
          'text': text,
        });
      }

      Future<Reply?> request() async {
        if (!authorityCurrent()) throw StateError('Agent authority changed');
        final requestView = List<Json>.unmodifiable(
          native == null && schema == null ? history : view,
        );
        beforeModelDispatch?.call();
        if (cancellation.cancelled || attemptCancel.cancelled) return null;
        if (native == null) return model!(requestView, _schemas);
        final stream = useNativeOutput && native is StructuredModelClient
            ? native.streamStructured(
                requestView,
                _schemas,
                attemptCancel,
                outputSchema: nativeSchema as Json,
              )
            : native.stream(requestView, _schemas, attemptCancel);
        if (cancellation.cancelled || attemptCancel.cancelled) return null;
        await for (final event
            in schema == null
                ? stream
                : _untilCancelled(stream, attemptCancel)) {
          if (!authorityCurrent() || attemptCancel.cancelled || expired())
            break;
          assembler.add(event);
          if (schema == null &&
              streaming &&
              onDelta != null &&
              event is TextDelta) {
            showDelta(display.add(event.text));
          }
          if (streaming && logDeltas) {
            if (schema == null &&
                event is TextDelta &&
                mcp == null &&
                evidenceSecrets.isEmpty)
              buffered.write(event.text);
            if (event is CallFragment) {
              final previous = progress[event.index];
              progress[event.index] = {
                'index': event.index,
                if ((event.name ?? previous?['name']) != null)
                  'name': event.name ?? previous?['name'],
                'argumentBytes':
                    (previous?['argumentBytes'] ?? 0) +
                    utf8.encode(event.arguments).length,
              };
            }
            if (buffered.length >= 4096)
              flush();
            else if (buffered.isNotEmpty || progress.isNotEmpty)
              flushTimer ??= Timer(const Duration(milliseconds: 250), flush);
          }
        }
        flush();
        if (cancellation.cancelled || attemptCancel.cancelled || expired())
          return null;
        return assembler.finish();
      }

      try {
        final response = await Future.any<Reply?>([
          request(),
          attemptCancel.signal.then((_) => null),
          cancellation.signal.then((_) => null),
        ]);
        if (!authorityCurrent() ||
            response == null ||
            cancellation.cancelled ||
            expired()) {
          flush();
          if (native != null)
            emit('modelAttemptAborted', {
              'attemptId': attemptId,
              'reason': cancellation.cancelled
                  ? 'cancelled'
                  : steering?.inputId != null
                  ? 'superseded'
                  : 'deadline',
              if (steering?.inputId != null) 'inputId': steering!.inputId,
              ...interruptedEvidence(),
            });
          ledger?.settleAttempt(attemptId, assembler, inputEstimate);
          if (ledger != null && (pending != null || commitDependencies != null))
            await commit();
          if (!cancellation.cancelled && steering?.inputId != null) {
            turn--;
            attempt = 1;
            continue;
          }
          return cancellation.cancelled
              ? await finish('cancelled')
              : await pause('deadline');
        }
        if (schema != null && response.calls.isNotEmpty) {
          final ids = {...dispatchedProviderIds};
          for (final call in response.calls) {
            if (call.providerId case final id? when !ids.add(id)) {
              throw const ModelError('replayedToolCall');
            }
          }
        }
        showDelta(display.flush());
        showThinking(thinkingDisplay.flush());
        reply = response;
      } on _JournalFailure {
        rethrow;
      } catch (e) {
        flush();
        ledger?.settleAttempt(attemptId, assembler, inputEstimate);
        if (ledger != null && (pending != null || commitDependencies != null))
          await commit();
        if (cancellation.cancelled) {
          if (native != null)
            emit('modelAttemptAborted', {
              'attemptId': attemptId,
              'reason': 'cancelled',
              ...interruptedEvidence(),
            });
          return finish('cancelled');
        }
        if (native == null) return finish('failed', {'reason': e.toString()});
        final error = e is ModelError ? e : const ModelError('protocol');
        final budgetFailure = schema == null ? null : budgetOverrun();
        if (budgetFailure != null) {
          emit('modelAttemptFailed', {
            ...metadata,
            'error': error.toJson(),
            'disposition': 'fail',
            ...interruptedEvidence(estimateMissing: true),
          });
          return finish('incomplete', {
            'reason': budgetFailure,
            'limit': budgetFailure,
          });
        }
        final rejectedNative =
            useNativeOutput &&
            error is! ContinuationRecovery &&
            (error.kind == 'invalidRequest' ||
                error.kind == 'unsupportedStructuredOutput');
        final missingAnswer =
            schema != null &&
            (error.kind == 'emptyResponse' || error.kind == 'truncatedStream');
        if (rejectedNative || missingAnswer) {
          final retry =
              canRetry &&
              (rejectedNative ||
                  repairOutput(
                    error.kind == 'emptyResponse'
                        ? 'The response contained no final JSON value.'
                        : 'The response stream ended before the final JSON was complete.',
                  ));
          emit('modelAttemptFailed', {
            ...metadata,
            'error': error.toJson(),
            'disposition': retry ? 'retry' : 'fail',
            ...interruptedEvidence(estimateMissing: true),
          });
          if (!retry) return finish('incomplete', {'reason': error.kind});
          useNativeOutput = false;
          attempt = 1;
          continue;
        }
        if (canRetry && error is ContinuationRecovery && recovery == null) {
          emit('modelAttemptFailed', {
            ...metadata,
            'error': error.toJson(),
            'disposition': 'retry',
            ...interruptedEvidence(estimateMissing: true),
          });
          recovery = error;
          attempt++;
          if (schema == null) turn--;
          continue;
        }
        if (error.kind == 'contextOverflow') {
          final retry = canRetry && !forceReduce;
          if (planner != null)
            planner!.calibration = max(1, planner!.calibration * 1.25);
          emit('modelAttemptFailed', {
            ...metadata,
            'error': error.toJson(),
            'disposition': retry
                ? 'retry'
                : nonInteractive
                ? 'fail'
                : 'pause',
            if (planner != null) 'nextCalibration': planner!.calibration,
            ...interruptedEvidence(estimateMissing: true),
          });
          if (!retry) return pause('contextOverflow');
          forceReduce = true;
          attempt++;
          if (schema == null) turn--;
          continue;
        }
        final limit = error.retryable
            ? 4
            : ['protocol', 'emptyResponse'].contains(error.kind)
            ? 2
            : 1;
        final delay =
            error.retryAfter ??
            Duration(
              milliseconds: Random().nextInt(1000 * (1 << (attempt - 1))),
            );
        final retry =
            canRetry && attempt < limit && delay <= const Duration(seconds: 60);
        emit('modelAttemptFailed', {
          ...metadata,
          'error': error.toJson(),
          'disposition': retry
              ? 'retry'
              : error.retryable && !nonInteractive
              ? 'pause'
              : 'fail',
          ...interruptedEvidence(estimateMissing: true),
        });
        if (!retry)
          return error.retryable
              ? await pause('providerUnavailable')
              : await finish(
                  error.kind == 'emptyResponse' ? 'incomplete' : 'failed',
                  {'reason': error.kind},
                );
        await Future.any([
          Future<void>.delayed(delay),
          cancellation.signal,
          attemptCancel.signal,
        ]);
        attempt++;
        if (schema == null) turn--;
        continue;
      } finally {
        steering?.attempt = null;
        flushTimer?.cancel();
        timeout?.cancel();
        completed.complete();
      }
      ledger?.settleAttempt(attemptId, assembler, inputEstimate);
      attempt = 1;
      forceReduce = false;
      recovery = null;
      final continuation = assembler.terminal?.continuation;
      final preamble =
          native != null && reply.kind == 'call' && assembler.text.isNotEmpty
          ? assembler.text.toString()
          : null;
      final actualInput = assembler.usage['inputTokens'];
      if (planner != null && actualInput is int && actualInput > 0) {
        final ratio = actualInput / max(1, planner!.rawSize(view, _schemas));
        planner!.calibration =
            (planner!.calibration + ratio.clamp(0.5, 2.0)) / 2;
      }
      var checkedAnswer = reply.text;
      String? validationError;
      if (reply.kind == 'answer' && schema != null) {
        try {
          checkedAnswer = maskKnownCredentials(
            protectedText(reply.text),
            displaySecrets(),
          );
          schema.decode(checkedAnswer);
        } on FormatException catch (error) {
          validationError = error.message;
        }
      }
      if (reply.kind == 'answer' && validateAnswer != null) {
        try {
          checkedAnswer = validateAnswer!(protectedText(reply.text));
        } on FormatException catch (error) {
          validationError = error.message;
        } catch (_) {
          validationError = 'The answer validator failed.';
        }
      }
      final previousTools = history.reversed.takeWhile(
        (row) => row['role'] == 'tool',
      );
      final guidance =
          previousTools
              .where(
                (row) =>
                    row['name'] == 'skill_activate' &&
                    row['result']?['trust'] == 'untrusted' &&
                    row['result']?['status'] == 'ok',
              )
              .firstOrNull?['toolCallId'] ??
          previousTools
              .map((row) => row['parentToolCallId'])
              .whereType<String>()
              .firstOrNull;
      final calls = <Json>[
        for (final request in reply.calls)
          {
            'toolCallId': newId(),
            'name': request.name,
            if (fileToolNames.contains(request.name))
              'localFile': _tools[request.name]?.workspaceRoot != null,
            'arguments': _freeze(request.arguments),
            'providerId': request.providerId,
            if (guidance != null) 'parentToolCallId': guidance,
            if (request.argumentsError != null)
              'argumentsError': request.argumentsError,
          },
      ];
      final bind = reply.kind == 'call' ? bindToolDependencies : null;
      if (bind != null) {
        for (final call in calls) {
          redactCredentialPayload(call['arguments'], found: rememberSecret);
        }
      }
      final responseCalls = bind != null
          ? calls
          : [
              for (final c in reply.calls)
                {'name': c.name, 'arguments': c.arguments},
            ];
      final checkedCalls = evidence({'calls': responseCalls})['calls'] as List;
      // Inspect native search data before any opaque continuation can be
      // persisted. A search result may carry more fields than its citation.
      final replayData = [
        if (continuation is List)
          for (final block in continuation.whereType<Json>())
            if (block.containsKey('content') ||
                block.containsKey('input') ||
                block['type'] == 'text' ||
                block.containsKey('citations'))
              block,
      ];
      Object? citations;
      if (replayData.isNotEmpty || assembler.citations.isNotEmpty) {
        // Learn across the whole payload before masking any field. The
        // original blocks stay intact for the in-memory tool exchange.
        final safe = redactCredentialPayload(
          [assembler.citations, replayData],
          known: known,
          knownScalar: knownScalar,
          found: rememberSecret,
          onRedacted: () => protectedTurn = true,
        );
        if (assembler.citations.isNotEmpty) citations = (safe as List).first;
      }
      if (!authorityCurrent() || cancellation.cancelled)
        return finish('cancelled');
      final bindings = bind == null
          ? null
          : dependencies.bind(checkedCalls.cast<Json>(), bind);
      emit('modelResponded', {
        ...metadata,
        if (bindings != null) ...{
          'successDependencies': bindings,
          'calls': calls,
          'taskRoleBindings': {
            for (final call in calls)
              if (checkpointTaskRole?.call(call) case final String role)
                call['toolCallId']: role,
          },
        },
        if (planner != null) 'nextCalibration': planner!.calibration,
        if (validationError == null &&
            (schema == null || reply.kind == 'call') &&
            continuation != null &&
            saveContinuation != null &&
            !protectedTurn &&
            (modelSecrets.isEmpty ||
                !displaySecrets().any(jsonEncode(continuation).contains)) &&
            !checkedCalls.any((call) => call['argumentsRedacted'] == true))
          'continuation': saveContinuation!(
            attemptId,
            native!.adapter,
            continuation,
          ),
        'kind': validationError == null ? reply.kind : 'incomplete',
        if (validationError == null) 'text': checkedAnswer,
        if (native != null) ...{
          if (validationError == null &&
              (schema == null || reply.kind == 'answer'))
            'content':
                reply.kind == 'answer' &&
                    (schema != null || validateAnswer != null)
                ? checkedAnswer
                : assembler.text.toString(),
          'stopReason': assembler.terminal!.reason,
          'rawStopReason': assembler.terminal!.raw,
          if (citations != null) 'citations': citations,
          ...assembler.accounting(),
          if (bindings == null) 'calls': responseCalls,
        },
      });
      // The session projection publishes actual usage on commit. Do not
      // dispatch calls or publish a final answer against the old claim.
      if ((ledger != null || bindings != null) &&
          (pending != null || commitDependencies != null)) {
        await commit();
      }
      if (cancellation.cancelled) return finish('cancelled');
      if (schema != null && expired()) return pause('deadline');
      if (budgetOverrun() case final reason?) {
        return finish('incomplete', {'reason': reason, 'limit': reason});
      }
      if (validationError != null) {
        if (canRetry && schema != null && repairOutput(validationError)) {
          continue;
        }
        return finish('failed', {
          'reason': 'answerValidation',
          'detail': validationError,
        });
      }
      if (reply.kind == 'answer')
        return finish('completed', {'answer': checkedAnswer});
      if (reply.kind == 'incomplete') {
        if (canRetry &&
            schema != null &&
            reply.text == 'maxOutputTokens' &&
            repairOutput(
              'The final answer was cut off. Produce a shorter JSON value.',
            )) {
          continue;
        }
        return finish('incomplete', {'reason': reply.text});
      }
      final visibleCalls = bindings == null ? calls : checkedCalls.cast<Json>();
      history.add({
        'role': 'assistant',
        if (preamble != null) 'preamble': preamble,
        if (continuation != null)
          'continuation': {'adapter': native!.adapter, 'data': continuation},
        if (visibleCalls.length == 1) ...visibleCalls.first,
        'calls': visibleCalls,
      });
      if (schema != null) {
        dispatchedProviderIds.addAll(
          reply.calls.map((call) => call.providerId).whereType<String>(),
        );
      }
      final status = await dispatch(calls);
      if (status != null) return status;
    }
    return finish('incomplete', {
      'reason': 'Turn limit reached',
      'limit': 'maxTurns',
    });
  }
}

/// A hook cannot turn an approval into an automatic allow, change process
/// containment, or add execution privileges outside the original request.
bool _elevatesHookCall(
  Json original,
  Json modified,
  Json? before,
  Json? after,
) {
  final previous = before?['resource'] as Json?;
  final next = after?['resource'] as Json?;
  return before?['verdict'] == 'ask' && after?['verdict'] == 'allow' ||
      modified['network'] == true && original['network'] != true ||
      modified['background'] == true && original['background'] != true ||
      next?['outsideWorkspace'] == true &&
          previous?['outsideWorkspace'] != true ||
      modified.containsKey('env') &&
          jsonEncode(modified['env']) != jsonEncode(original['env']);
}

class PolicyDenied implements Exception {
  final Json details;
  PolicyDenied(this.details);
}

String? _stale(
  Json proposal,
  Json execution,
  Json saved, {
  required bool human,
}) {
  if (execution['verdict'] == 'deny')
    return switch (execution['deciding']['code']) {
      'blocklisted' => 'blocklisted',
      'planMode' => 'permissionModeTightened',
      _ => 'denyRuleAdded',
    };
  if (proposal['fingerprint'] != execution['fingerprint'])
    return 'fingerprintChanged';
  if (proposal['permissionModeRevision'] != execution['permissionModeRevision'])
    return 'permissionModeTightened';
  for (final key in ['ruleId', 'grantId']) {
    final bound = saved[key] ?? proposal['deciding'][key];
    if (bound != null &&
        !(execution['matches'] as List).any((r) => r[key] == bound))
      return key == 'ruleId' ? 'ruleRevoked' : 'grantRevoked';
  }
  if (!human && execution['verdict'] != 'allow') return 'policyChanged';
  return null;
}

/// Cancels the subscription even when a custom model sends no more events.
Stream<ModelDelta> _untilCancelled(
  Stream<ModelDelta> stream,
  Cancellation cancel,
) async* {
  if (cancel.cancelled) return;
  final iterator = StreamIterator(stream);
  final stop = cancel.onCancel(() {
    unawaited(iterator.cancel().catchError((Object _) {}));
  });
  try {
    while (!cancel.cancelled && await iterator.moveNext()) {
      if (cancel.cancelled) return;
      yield iterator.current;
    }
  } finally {
    stop();
    await iterator.cancel();
  }
}
