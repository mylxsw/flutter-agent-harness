part of '../durable.dart';

Json? _activeExpert(List<Json> rows) {
  for (final row in rows.reversed) {
    if (row['type'] == 'expertReturned') return null;
    if (row['type'] == 'expertHandoff') return row;
  }
  return null;
}

Json? _expertRequest(List<Json> rows, String request) => rows
    .where(
      (row) =>
          const {'expertHandoff', 'expertRequest'}.contains(row['type']) &&
          row['requestId'] == request,
    )
    .lastOrNull;

/// An operator-owned prefix admits an explicit request to one expert. Matching
/// is case-insensitive and ends at whitespace, punctuation, or end of input.
final class ExpertRoutes {
  ExpertRoutes(Map<String, List<String>> prefixes)
    : _prefixes = Map.unmodifiable({
        for (final entry in prefixes.entries)
          entry.key: List<String>.unmodifiable(entry.value.map(_normalize)),
      }) {
    if (_prefixes.entries.any(
      (entry) =>
          !TaskRole.isValidName(entry.key) ||
          entry.value.isEmpty ||
          entry.value.any((prefix) => prefix.isEmpty),
    )) {
      throw const FormatException('Invalid expert routes.');
    }
  }

  static String _normalize(String value) => value.trim().toLowerCase();
  final Map<String, List<String>> _prefixes;
  bool get isEmpty => _prefixes.isEmpty;

  String? match(String task) {
    final text = _normalize(task);
    final matches = [
      for (final entry in _prefixes.entries)
        if (entry.value.any(
          (prefix) =>
              text.startsWith(prefix) &&
              (text.length == prefix.length ||
                  RegExp(
                    r'^[\s:,.!?]',
                  ).hasMatch(text.substring(prefix.length))),
        ))
          entry.key,
    ];
    if (matches.length > 1) {
      throw const FormatException('Ambiguous expert request.');
    }
    return matches.firstOrNull;
  }
}

/// The original allowances for a routed turn. A retry reads these from the
/// receipt. A paused turn uses DurableSession's original constraints.
typedef ExpertLimits = ({
  int? maxTurns,
  int? tokenBudget,
  int? costLimit,
  DateTime? deadline,
});

/// Safe operator identifier for an unresolved expert effect.
typedef PendingExpertEffect = ({
  String call,
  String capability,
  String revision,
  SideEffect sideEffect,
});

final class ExpertEffectPending implements Exception {
  const ExpertEffectPending(this.call);
  final String call;
  @override
  String toString() =>
      'Expert effect $call requires verification. Use /resolve-expert $call RECEIPT after checking the external outcome.';
}

/// Persisted presentation fields used to verify the current expert scope.
typedef ExpertOwnership = ({
  String name,
  String revision,
  String? permissionMode,
});

/// A local or portable logical conversation. Only the user's routed request
/// crosses the ownership boundary. Each activation gets a private transcript.
final class ExpertHandoff {
  ExpertHandoff.file(this.primary, this.routes, this.resolve) : _stored = null;

  ExpertHandoff.stored(this.primary, this.routes, this.resolve, Sessions store)
    : _stored = store;

  final DurableSession primary;
  final ExpertRoutes routes;
  final AgentBinding Function(String name) resolve;
  Directory get _effectRoot =>
      primary.effectDirectory ??
      primary.store?.directory ??
      primary.directory.parent;
  SessionStore get _fileStore => SessionStore(
    Directory(p.join(_effectRoot.path, 'agent-sessions', 'handoffs')),
  );
  final Sessions? _stored;
  static final _bounded = Expando<Map<String, Expando<AgentBinding>>>();

  Future<String?> owner() async =>
      _activeExpert(await primary._authorizedHistory())?['expert']?['name']
          as String?;

  ExpertOwnership? get fileOwnershipDetails {
    final rows = Session.history(primary.directory).toList();
    primary._verifyScope(rows);
    return _ownership(rows);
  }

  ({String name, String? permissionMode})? get fileOwnership =>
      _displayOwnership(fileOwnershipDetails);

  static ({String name, String? permissionMode})? _displayOwnership(
    ExpertOwnership? owner,
  ) => owner == null
      ? null
      : (name: owner.name, permissionMode: owner.permissionMode);

  static ExpertOwnership? _ownership(List<Json> rows) {
    final active = _activeExpert(rows);
    if (active == null) return null;
    final mode = rows.reversed
        .where(
          (row) =>
              row['expertSession'] == active['expertSession'] &&
              row['effectivePermissionMode'] is String,
        )
        .firstOrNull;
    return (
      name: active['expert']['name'] as String,
      revision: active['expert']['revision'] as String,
      permissionMode: mode?['effectivePermissionMode'] as String?,
    );
  }

  String? get fileOwner => fileOwnership?.name;

  void _verifyChild(List<Json> rows, String parent, Json activation) {
    final header = rows.first;
    if (header['handoffParent'] != parent ||
        digest(header['agent']) != digest(activation['expert'])) {
      throw StateError('Invalid expert journal binding.');
    }
  }

  /// Read only reconciliation identifiers using primary authorization.
  Future<List<PendingExpertEffect>> pendingEffects() async {
    final rows = await primary._authorizedHistory();
    final active = _activeExpert(rows);
    if (active == null) return const [];
    final child = await _repository(active['expertSession']).history();
    _verifyChild(child, rows.first['sessionId'], active);
    primary.agent?.checkAuthority();
    return [
      for (final row in Transcript.fold(child).unresolved)
        if (externalEffectCapability(row) case final capability?)
          (
            call: row['toolCallId'] as String,
            capability: capability['id'] as String,
            revision: capability['revision'] as String,
            sideEffect: SideEffect.values.byName(row['sideEffect']),
          ),
    ];
  }

  /// Logical usage evidence with no expert message, tool, or model contents.
  Iterable<Json> fileUsageRows() sync* {
    final rows = Session.history(primary.directory).toList();
    primary._verifyScope(rows);
    for (final activation in rows.where((r) => r['type'] == 'expertHandoff')) {
      final child = Session.history(
        _fileStore.resolveId(activation['expertSession']),
      ).toList();
      _verifyChild(child, rows.first['sessionId'], activation);
      for (final row in child) {
        if (const {
          'runStarted',
          'modelRequested',
          'modelResponded',
          'modelUsageReported',
          'modelAttemptFailed',
          'modelAttemptAborted',
        }.contains(row['type'])) {
          yield {
            'type': row['type'],
            'runId': row['runId'],
            if (row['attemptId'] is String) 'attemptId': row['attemptId'],
            if (row['usage'] case final Json usage)
              'usage': {
                for (final field in [
                  'inputTokens',
                  'outputTokens',
                  'cachedInputTokens',
                  'cacheWriteTokens',
                  'reasoningTokens',
                ])
                  if (usage[field] is int) field: usage[field],
                if (usage['source'] == 'estimated') 'source': 'estimated',
              },
          };
        }
      }
    }
  }

  /// Ensure a bounded turn can be charged in its original currency.
  static void validatePricing(
    int? costLimit,
    String? sessionCurrency,
    Json? prices,
  ) {
    if (costLimit == null && sessionCurrency == null) return;
    final currency = prices?['currency'] ?? 'USD';
    if ((costLimit != null && currency != 'USD') ||
        (sessionCurrency != null && currency != sessionCurrency) ||
        ['inputPerMillion', 'outputPerMillion'].any((field) {
          final rate = prices?[field];
          return rate is! num || !rate.isFinite || rate < 0;
        })) {
      throw const FormatException(
        'Expert cost limits require valid rates in the budget currency.',
      );
    }
  }

  Future<void> _commit(SessionJournal writer) async {
    if (writer case final BufferedEventLog buffered) await buffered.flush();
  }

  void _idle(Transcript transcript) {
    if (transcript.unresolved.isNotEmpty) {
      throw StateError('Reconcile the outstanding effect before handoff.');
    }
    if (transcript.pause != null || transcript.unfinished.isNotEmpty) {
      throw StateError('Finish or cancel the active turn before handoff.');
    }
  }

  AgentBinding _bind(String name, String workspace, String mode) {
    final root = primary.agent;
    if (root?.definition.name == name) {
      throw StateError('An expert route cannot target the primary agent.');
    }
    final binding = resolve(name);
    binding.checkAuthority();
    if (binding.definition.name != name ||
        binding.parentAuthority != null ||
        binding.identity['workspace'] != workspace) {
      throw StateError('The expert is outside the conversation authority.');
    }
    if (root != null &&
        (!root.definition.tools.containsAll(binding.definition.tools) ||
            !root.definition.skills.containsAll(binding.definition.skills) ||
            !root.definition.mcp.containsAll(binding.definition.mcp) ||
            binding.capMode(root.definition.permissionMode) !=
                binding.definition.permissionMode)) {
      throw StateError('The expert would widen the primary agent authority.');
    }
    if (root == null &&
        binding.capMode(mode) == binding.definition.permissionMode) {
      return binding;
    }
    final byMode = _bounded[root ?? binding] ??= {};
    final bindings = byMode.putIfAbsent(mode, Expando<AgentBinding>.new);
    return bindings[binding] ??= AgentBinding._(
      binding.definition,
      binding.identity,
      () {
        root?.checkAuthority();
        binding.checkAuthority();
      },
      binding._modelFactory,
      binding._memorySource,
      null,
      permissionCeiling: mode,
    );
  }

  SessionRepository _repository(String id) =>
      _stored?.session(id) ?? FileSessionRepository(_fileStore.resolveId(id));

  DurableSession _session(String id, String parent, AgentBinding binding) {
    final repository = _repository(id);
    final session = repository is FileSessionRepository
        ? DurableSession(
            repository.directory,
            agent: binding,
            redactJournal: primary.redactJournal,
            suppliedWorkspace: primary.suppliedWorkspace,
            effectDirectory: _effectRoot,
          )
        : DurableSession.stored(
            repository,
            agent: binding,
            redactJournal: primary.redactJournal,
            suppliedWorkspace: primary.suppliedWorkspace,
          );
    return session.._handoffParent = parent;
  }

  /// Return is available to the primary operator even if the expert was
  /// revoked. An outstanding effect must first be reconciled by the host.
  Future<void> returnToPrimary() async {
    final writer = await primary._open(controlHandoff: true);
    try {
      final active = _activeExpert(writer.rows);
      if (active == null) return;
      final id = active['expertSession'] as String;
      final repository = _repository(id);
      final expert = await repository.open(redact: primary.redactJournal);
      try {
        _verifyChild(expert.rows, writer.sessionId, active);
        var transcript = Transcript.fold(expert.rows);
        if (transcript.unresolved.firstOrNull case final pending?) {
          throw ExpertEffectPending(pending['toolCallId']);
        }
        if (Transcript.pendingGrants(expert.rows).isNotEmpty) {
          throw const GrantRecoveryRequired();
        }
        for (final event in transcript.recoveryRecords()) {
          expert.record(event);
        }
        transcript = Transcript.fold(expert.rows);
        if (transcript.pause case final pause?) {
          final dataset = repository is FileSessionRepository
              ? DurableSession(repository.directory)
              : DurableSession.stored(repository);
          final request =
              dataset._pausedCancellation(expert.rows, pause)?['requestId']
                  as String? ??
              newId();
          expert.record({
            'type': 'cancelRequested',
            'runId': pause['runId'],
            'turnId': pause['runId'],
            'requestId': request,
          });
          dataset._finishCancellation(expert, transcript, pause, request, null);
        }
        _idle(Transcript.fold(expert.rows));
        await _commit(expert);
        final copied = {
          for (final row in writer.rows)
            if (row['expertSession'] == id) row['expertBudgetSequence'],
        };
        for (final row in expert.rows) {
          if (!_charge(row) || copied.contains(row['sequence'])) continue;
          writer.record({
            'type': row['type'],
            'reservationId': row['reservationId'],
            for (final field in ['actual', 'tokens', 'costMicros', 'recovered'])
              if (row.containsKey(field)) field: row[field],
            'expertSession': id,
            'expertBudgetSequence': row['sequence'],
          });
        }
      } finally {
        await expert.close();
      }
      primary.agent?.checkAuthority();
      writer.record({
        'type': 'expertReturned',
        'expert': active['expert'],
        'expertSession': active['expertSession'],
      });
      await _commit(writer);
    } finally {
      await writer.close();
    }
  }

  /// Acknowledge an external outcome already verified by the operator.
  /// The host authorizes the exact effect and receipt. No tool is invoked.
  Future<void> acknowledgeEffect(
    String call,
    String receipt,
    AuthorizeEffectReceipt authorize,
  ) async {
    final writer = await primary._open(controlHandoff: true);
    try {
      final active = _activeExpert(writer.rows);
      if (active == null) {
        throw StateError('No expert owns this conversation.');
      }
      final id = active['expertSession'] as String;
      final repository = _repository(id);
      final rows = await repository.history();
      final header = rows.first;
      _verifyChild(rows, writer.sessionId, active);
      final row = Transcript.fold(rows).calls[call];
      final capability = row == null ? null : externalEffectCapability(row);
      if (capability == null) {
        throw StateError('No matching external effect for this receipt.');
      }
      bool authorizePrimary(
        String workspace,
        String session,
        String call,
        String receipt,
        ExternalEffect effect,
      ) {
        primary.agent?.checkAuthority();
        return authorize(workspace, session, call, receipt, effect);
      }

      final recovery = repository is FileSessionRepository
          ? SessionEffectRecovery.file(repository.directory, authorizePrimary)
          : SessionEffectRecovery.stored(_stored!.store, id, authorizePrimary);
      await recovery.acknowledge(
        workspace: header['workspace'],
        session: id,
        call: call,
        receipt: receipt,
        effect: (
          id: capability['id'],
          revision: capability['revision'],
          sideEffect: SideEffect.values.byName(row!['sideEffect']),
        ),
      );
    } finally {
      await writer.close();
    }
  }

  static bool _charge(Json row) =>
      row['reservationId'] is String &&
      const {
        'budgetReserved',
        'budgetReleased',
        'budgetSettled',
      }.contains(row['type']);

  /// Returns null when the caller should submit to the primary. The callback
  /// is a trusted host adapter. It must finish its work before returning and
  /// submit the given request and constraints to the supplied durable session.
  Future<TurnOutcome?> dispatch(
    String request,
    String task, {
    required ExpertLimits limits,
    required Future<TurnOutcome> Function(DurableSession, ExpertLimits) run,
    List<ImageContent> images = const [],
    bool resume = false,
    String permissionMode = 'default',
    Cancellation? cancel,
    bool knownExpert = false,
    void Function(AgentBinding, ExpertLimits, String? budgetCurrency)? prepare,
    void Function(({String name, String? permissionMode})?)? onOwnership,
    void Function(ExpertOwnership?)? onOwnershipDetails,
  }) async {
    void notifyOwnership(ExpertOwnership? owner) {
      onOwnership?.call(_displayOwnership(owner));
      onOwnershipDetails?.call(owner);
    }

    // File owners can go directly to the lease when a route is possible.
    // A negative check must still inspect persisted ownership and replay.
    String? matched;
    FormatException? ambiguous;
    if (!resume) {
      try {
        matched = routes.match(task);
      } on FormatException catch (error) {
        ambiguous = error;
      }
    }
    if (!knownExpert && matched == null && ambiguous == null) {
      final snapshot = await primary._authorizedHistory();
      if (_activeExpert(snapshot) == null &&
          _expertRequest(snapshot, request) == null) {
        notifyOwnership(null);
        return null;
      }
    }
    final writer = await primary._open(controlHandoff: true);
    final token = cancel ?? Cancellation();
    final ended = Completer<void>();
    try {
      if (primary._closing != null) throw StateError('Session is closed.');
      primary._turnToken = token;
      primary._turnEnded = ended;
      final state = Transcript.fold(writer.rows);
      if (!resume) {
        final prior = primary.duplicate(
          state,
          request,
          task,
          active: false,
          images: images,
        );
        if (prior != null) return prior;
      }
      if (resume &&
          state.events.any(
            (row) => row['type'] == 'runResumed' && row['requestId'] == request,
          )) {
        return null;
      }
      final active = _activeExpert(writer.rows);
      notifyOwnership(_ownership(writer.rows));
      final previous = _expertRequest(writer.rows, request);
      if (writer.rows.any(
        (row) =>
            row['type'] == 'expertRequestAbandoned' &&
            row['requestId'] == request,
      )) {
        throw StateError('This expert request was abandoned.');
      }
      final target = previous ?? active;
      if (target == null && ambiguous != null) throw ambiguous;
      final name = target?['expert']?['name'] as String? ?? matched;
      if (name == null) return null;
      final workspace = writer.rows.first['workspace'] as String?;
      if (workspace == null) {
        throw StateError('Expert routes require a workspace identity.');
      }
      var mode = parsePermissionMode(permissionMode);
      if (target != null) {
        final scope = target['expertSession'];
        for (final event in writer.rows) {
          final recorded = event['permissionMode'];
          if (event['expertSession'] == scope &&
              recorded is String &&
              permissionModeRank(recorded) < permissionModeRank(mode)) {
            mode = recorded;
          }
        }
      }
      final binding = _bind(name, workspace, mode);
      if (target != null &&
          digest(target['expert']) != digest(binding.identity)) {
        throw StateError('The conversation expert authority has changed.');
      }
      if (token.cancelled) return TurnOutcome(request, 'cancelled', 3);

      final input = requestInputDigest(task, images);
      if (previous != null &&
          (previous['input'] != input || previous['resume'] != resume)) {
        throw const FormatException('Request id was used for different input.');
      }
      final caps = writer.rows
          .where(
            (row) =>
                row['type'] == 'constraintsDeclared' &&
                row['scope'] == 'session',
          )
          .lastOrNull;
      if (previous != null) {
        limits = (
          maxTurns: previous['maxTurns'],
          tokenBudget: previous['tokenBudget'],
          costLimit: previous['costLimit'],
          deadline: DateTime.tryParse(previous['deadline'] ?? ''),
        );
      }
      final currency = caps?['costMicros'] == null
          ? null
          : (caps?['prices']?['currency'] as String? ?? 'USD');
      if (previous == null ||
          active?['expertSession'] == target?['expertSession']) {
        prepare?.call(binding, limits, currency);
        binding.checkAuthority();
      }
      var id = target?['expertSession'] as String?;
      if (id == null) {
        _idle(state);
        if (primary.hasLiveJobs) {
          throw StateError('Wait for primary jobs before handoff.');
        }
        id = _stored == null
            ? p.basename(
                _fileStore
                    .create(
                      Directory(workspace),
                      agent: binding,
                      handoffParent: writer.sessionId,
                    )
                    .path,
              )
            : await _stored.create(
                workspace: workspace,
                agent: binding,
                handoffParent: writer.sessionId,
              );
        binding.checkAuthority();
        primary.agent?.checkAuthority();
        if (token.cancelled) return TurnOutcome(request, 'cancelled', 3);
      }
      final session = _session(id, writer.sessionId, binding);
      if (caps != null) {
        final accounting = primary.engine?.orchestrator;
        session._handoffCurrency = currency;
        session._handoffBudget = (history) => DurableSession._remaining(
          primary._taskBudgetDirectory(accounting),
          accounting,
          [...writer.rows, ...history.where(_charge)],
          caps,
        );
      }
      try {
        if (previous != null && active?['expertSession'] != id) {
          final transcript = await session.read();
          final result = resume
              ? null
              : session.duplicate(
                  transcript,
                  request,
                  task,
                  active: false,
                  images: images,
                );
          if (result != null) return result;
          throw StateError(
            'The request belongs to a previous expert activation.',
          );
        }
        if (previous == null) {
          if (active != null) {
            final last = writer.rows.reversed.firstWhere(
              (row) =>
                  row['expertSession'] == id &&
                  const {
                    'expertHandoff',
                    'expertRequest',
                  }.contains(row['type']),
            );
            final history = await session._authorizedHistory();
            if (!history.any(
              (row) =>
                  row['requestId'] == last['requestId'] &&
                  const {'runStarted', 'runResumed'}.contains(row['type']),
            )) {
              writer.record({
                'type': 'expertRequestAbandoned',
                'expertSession': id,
                'requestId': last['requestId'],
              });
            }
          }
          writer.record({
            'type': active == null ? 'expertHandoff' : 'expertRequest',
            'expert': binding.identity,
            'expertSession': id,
            'permissionMode': mode,
            'effectivePermissionMode': binding.capMode(mode),
            'requestId': request,
            'input': input,
            'resume': resume,
            'maxTurns': limits.maxTurns,
            'tokenBudget': limits.tokenBudget,
            'costLimit': limits.costLimit,
            'deadline': limits.deadline?.toUtc().toIso8601String(),
          });
          await _commit(writer);
        }
        notifyOwnership(_ownership(writer.rows));
        session._expertAdmission = (
          request: request,
          input: input,
          resume: resume,
          limits: limits,
          cancel: token,
        );
        final TurnOutcome result;
        try {
          result = await run(session, limits);
        } on UnknownEffect catch (error) {
          if (error.session == id) throw ExpertEffectPending(error.call);
          rethrow;
        }
        try {
          binding.checkAuthority();
        } catch (_) {
          return TurnOutcome(result.turnId, 'cancelled', 3);
        }
        return result;
      } finally {
        await session.close();
      }
    } finally {
      try {
        await writer.close();
      } finally {
        if (identical(primary._turnEnded, ended)) {
          primary._turnEnded = null;
          primary._turnToken = null;
        }
        ended.complete();
      }
    }
  }
}
