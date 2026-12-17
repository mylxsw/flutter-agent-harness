import 'dart:async';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'capability.dart';
import 'agent.dart';
import 'command.dart';
import 'policy.dart';
import 'rules.dart';
import 'runtime.dart';
import 'sandbox.dart';
import 'workspace.dart';

import 'src/digest.dart';
export 'src/digest.dart';

class PolicyOptions {
  final AgentBinding? agent;
  final CommandOutputFilter? filterOutput;
  final Map<String, Tool> Function(HarnessPolicy)? capabilities;
  final String permissionMode, role, decisionSource;
  final Directory? policyHome;
  final Rules? storedRules;
  final SandboxVerification? sandbox;

  final Iterable<String> privatePaths;
  final Set<String> passEnv, block;
  final Json model;
  final Future<String> Function(Json)? decide;
  final Future<ApprovalDecision> Function(Json)? decideWithReason;
  PolicyOptions({
    this.agent,
    this.filterOutput,
    this.capabilities,
    String permissionMode = 'default',
    this.role = 'coding',
    this.policyHome,
    this.storedRules,
    this.sandbox,
    this.privatePaths = const [],
    this.passEnv = const {},
    this.block = const {},
    this.model = const {'mode': 'scripted'},
    this.decisionSource = 'prompt',
    this.decide,
    this.decideWithReason,
  }) : permissionMode =
           agent?.capMode(permissionMode) ??
           parsePermissionMode(permissionMode);
}

class HarnessPolicy
    implements
        PolicyGate,
        ConnectedToolRegistry,
        RefreshablePolicy,
        WorkspaceGrantPolicy,
        ModelToolPolicy {
  Future<Map<String, Tool>> Function()? refreshConnectedTools;
  @override
  Future<Map<String, Tool>> connectedTools() async {
    if (options.agent?.parentAuthority != null) await refreshRules();
    final connected = await refreshConnectedTools?.call() ?? {};
    tools.removeWhere((_, tool) => tool is ConnectedTool);
    connected.removeWhere((name, _) => tools.containsKey(name));
    if (options.agent case final agent?) {
      connected.removeWhere((name, tool) => !agent.allowsTool(name, tool));
    }
    tools.addAll(connected);
    return connected;
  }

  final PolicyOptions options;
  final Workspace? _workspace;
  final String workspaceId;
  final String? sessionScope;
  String? get fileRoot => _workspace?.root;
  Workspace get workspace =>
      _workspace ?? (throw ToolFailure('workspaceUnavailable'));
  final CommandTools? _commands;
  bool get commandsAvailable => _commands != null;
  CommandTools get commands =>
      _commands ?? (throw ToolFailure('commandsUnavailable'));
  List<Json>? _loaded;
  Future<void> _rulesRefresh = Future.value();
  List<Json> get _storedRows =>
      _loaded ??
      (options.storedRules == null
          ? const []
          : throw StateError('Refresh stored rules before use'));
  List<Json> get _history => rules?.history() ?? _storedRows;
  final _refreshers = <Future<void> Function(String, Json)>[];
  void onRefresh(Future<void> Function(String, Json) callback) =>
      _refreshers.add(callback);

  @override
  Future<void> refresh(String name, Json arguments) async {
    await refreshRules();
    for (final load in _refreshers) {
      await load(name, arguments);
    }
  }

  @override
  Future<void> refreshRules() async {
    await options.agent?.parentAuthority?.refreshRules();
    if (options.storedRules case final stored?) {
      if (stored.workspaceId != workspaceId || rules != null)
        throw StateError('Conflicting rule scope');
      Future<void> readLatest() async {
        _loaded = await stored.history();
      }

      final next = _rulesRefresh.then(
        (_) => readLatest(),
        onError: (Object _, StackTrace _) => readLatest(),
      );
      _rulesRefresh = next;
      await next;
    }
  }

  /// Initialize a hosted policy before synchronous snapshot/decision access.
  Future<HarnessPolicy> initialize() async {
    await refresh('', const {});
    return this;
  }

  // This scope is synchronous. Never expose a transaction's rules across awaits.
  void checkLockedRules(Json? value, void Function() authorize) {
    final previous = _loaded;
    try {
      _loaded = options.storedRules!.snapshot(value).history();
      authorize();
    } finally {
      _loaded = previous;
    }
  }

  final RuleStore? rules;
  final Map<String, Tool> tools;
  final List<Json> grants;
  final void Function(Json) record;
  final Future<void> Function(Json)? check;
  late String _permissionMode = options.permissionMode;
  int tighteningRevision = 0;
  String get permissionMode =>
      options.agent?.capMode(_permissionMode) ?? _permissionMode;
  set permissionMode(String value) {
    value = options.agent?.capMode(value) ?? value;
    if (permissionModeRank(value) < permissionModeRank(_permissionMode)) {
      tighteningRevision++;
    }
    _permissionMode = value;
  }

  HarnessPolicy(
    this.options,
    Workspace workspace,
    CommandTools commands,
    this.rules,
    this.tools,
    this.grants,
    this.record, {
    this.check,
    this.sessionScope,
  }) : _workspace = workspace,
       workspaceId = workspace.root,
       _commands = commands;

  HarnessPolicy.hosted(
    this.options,
    this.workspaceId, {
    Workspace? files,
    this.sessionScope,
    List<Json> history = const [],
    void Function(Json)? record,
  }) : _workspace = files,
       _commands = null,
       rules = options.policyHome == null || options.storedRules != null
           ? null
           : RuleStore(options.policyHome!, workspaceId, workspace: files),
       grants = sessionGrants(history),
       check = null,
       record = record ?? ((_) => throw StateError('No session journal')),
       tools = {if (files != null) ...files.tools(writable: true)} {
    if (files != null &&
        (p.isAbsolute(workspaceId) && files.root != workspaceId ||
            options.storedRules?.workspace != null &&
                options.storedRules!.workspace!.root != files.root))
      throw ArgumentError('Workspace mismatch');
    _registerCapabilities(this);
  }
  @override
  String get role => options.role;
  bool get fold => Platform.isMacOS || Platform.isWindows;
  Json resource(String name, Json args) {
    if (name == 'ask_user') return {'kind': 'question'};
    if (const {
      'team_work',
      'task_dispatch',
      'task_status',
      'task_list',
      'task_message',
      'task_wait',
      'task_cancel',
    }.contains(name)) {
      return {'kind': 'task'};
    }
    if (name == 'history_search') return {'kind': 'history'};
    if (name == 'run_command') return commands.resolve(args);
    if (name == 'run_shell') return commands.resolveShell(args);
    if (name == 'job_list') return {'kind': 'job'};
    if (name == 'job_status' || name == 'job_cancel') {
      if (!commands.jobs.containsKey(args['jobId']))
        throw ToolFailure('unknownJob');
      return {'kind': 'job', 'jobId': args['jobId']};
    }
    if (!const {
      'read_file',
      'list_dir',
      'search_text',
      'glob_files',
      'edit_file',
      'write_file',
      'delete_file',
    }.contains(name)) {
      throw ToolFailure('unknownResource');
    }
    try {
      return {
        'kind': 'path',
        'path': workspace.relative(
          workspace.resolve(
            ['list_dir', 'search_text', 'glob_files'].contains(name)
                ? observationPath(args)
                : args['path'] ?? '.',
          ),
        ),
        'match': 'exact',
      };
    } catch (_) {
      throw ToolFailure('outsideWorkspace');
    }
  }

  @override
  Json decision(String name, Tool tool, Json args) =>
      simulate(name, tool, args);
  Json simulate(String name, Tool tool, Json args, {Json? hypothetical}) {
    if (options.agent?.allowsTool(name, tool) == false) {
      throw ToolFailure('agentToolDenied');
    }
    final capability = tool.resolveCapability?.call(args);
    if (capability != null &&
        options.agent?.allowsCapability(capability) == false) {
      throw ToolFailure('agentCapabilityDenied');
    }
    if (capability != null && !capability.roles.contains(role)) {
      throw ToolFailure('roleDenied');
    }
    final parent = options.agent?.parentAuthority?.decision(name, tool, args);
    final path = capability?.readPath;
    if (path != null) {
      try {
        if (workspace.relative(workspace.resolve(path)) != path) {
          throw ToolFailure('outsideWorkspace');
        }
      } catch (_) {
        throw ToolFailure('outsideWorkspace');
      }
    }
    final target = capability?.toJson() ?? resource(name, args);
    final rows = _history;
    final active = [
      ...RuleStore.fold(rows),
      ...grants,
      if (hypothetical != null) {...hypothetical, 'hypothetical': true},
    ];
    final command = capability?.command;
    final decision = evaluate(
      permissionMode,
      role,
      name,
      policyEffect(name, tool.metaFor(name).sideEffect.name, permissionMode),
      command?['blocked'] == true ? {...target, 'blocked': true} : target,
      [
        for (final rule in active)
          if (capability != null && _deniesUnderlying(rule, name, capability))
            {
              ...rule,
              'tool': name,
              'toolMajor': tool.metaFor(name).major,
              'scope': {'kind': 'any'},
            }
          else if (capability == null || rule['effect'] == 'deny')
            rule,
      ],
      foldCase: fold,
      major: tool.metaFor(name).major,
      blocklist: _commands?.blocklist ?? defaultBlocklist,
    );
    if (capability?.requiresApproval == true &&
        permissionMode != 'bypassPermissions' &&
        decision['verdict'] == 'allow') {
      decision['verdict'] = 'ask';
      decision['deciding'] = {'code': 'capabilityConsent'};
    }
    // A pinned Skill only loads reviewed local text.
    if (capability?.trustedSkill == true &&
        permissionMode == 'acceptEdits' &&
        decision['verdict'] == 'ask') {
      decision['verdict'] = 'allow';
      decision['deciding'] = {'code': 'trustedSkill'};
    }
    if (target['kind'] == 'job' && decision['verdict'] != 'deny') {
      decision['verdict'] = 'allow';
      decision['deciding'] = {'code': 'ownJob'};
    }
    if (parent?['verdict'] == 'deny' ||
        parent?['verdict'] == 'ask' && decision['verdict'] == 'allow') {
      decision['verdict'] = parent!['verdict'];
      decision['deciding'] = {'code': 'parentAuthority'};
    }
    return {
      ...decision,
      if (capability?.launchPreview != null)
        'launchPreview': capability!.launchPreview,
      'principal': Principal.agent(role).toJson(),
      'workspace': workspaceId,
      'ruleStore': rules?.file.path,
      'permissionModeRevision': tighteningRevision,
      'ruleRevision': rows.length,
      'reasons': [
        decision['deciding'],
        for (final match in decision['matches'])
          if (match['ruleId'] != decision['deciding']['ruleId'])
            {
              'code': match['effect'] == 'deny' ? 'ruleDeny' : 'ruleAllow',
              'ruleId': match['ruleId'],
            },
      ],
      'offers': decision['verdict'] == 'ask' ? offers(decision) : <String>[],
      if (decision['verdict'] == 'ask' && bounded(target))
        'offeredScope': ruleScope(target),
      'fingerprint': digest({
        'workspace': workspaceId,
        'role': role,
        if (parent != null) 'parentFingerprint': parent['fingerprint'],
        'tool': name,
        'toolVersion': tool.metaFor(name).version,
        'resource': Map.of(target)..remove('isolation'),
        if (path != null) 'readPath': path,
        if (command != null) 'command': Map.of(command)..remove('isolation'),
        'argumentsSha256': digest(args),
      }),
    };
  }

  bool _deniesUnderlying(Json rule, String name, CapabilityResource resource) {
    if (rule['effect'] != 'deny') return false;
    final command = resource.command;
    if (command != null && ['command', 'any'].contains(rule['scope']['kind'])) {
      return matches(rule, command, role, 'run_command', fold) ||
          matches(rule, command, role, name, fold);
    }
    final path = resource.readPath;
    if (path == null || !['path', 'any'].contains(rule['scope']['kind']))
      return false;
    final target = {'kind': 'path', 'path': path, 'match': 'exact'};
    return matches(rule, target, role, 'read_file', fold) ||
        matches(rule, target, role, name, fold);
  }

  @override
  bool get filterModelTools => options.agent != null;

  @override
  Future<void> refreshModelToolRules() => refreshRules();

  @override
  bool mayAdvertise(String name, Tool tool) {
    if (options.agent?.parentAuthority?.mayAdvertise(name, tool) == false)
      return false;
    return ![...RuleStore.fold(_history), ...grants].any(
      (rule) =>
          rule['effect'] == 'deny' &&
          rule['scope']['kind'] == 'any' &&
          matches(rule, const {}, role, name, fold, tool.metaFor(name).major),
    );
  }

  /// Metadata visibility respects the same role and explicit deny rules.
  bool canDiscover(String name, CapabilityResource resource) {
    if (options.agent case final agent?) {
      final admittedTool =
          agent.definition.tools.contains(name) ||
          (name.startsWith('mcp__') &&
              resource.id.startsWith('mcp:') &&
              agent.definition.tools.contains('mcp_invoke'));
      if (!admittedTool || !agent.allowsCapability(resource)) return false;
    }
    if (options.agent?.parentAuthority?.canDiscover(name, resource) == false) {
      return false;
    }
    if (!resource.roles.contains(role)) return false;
    return ![...RuleStore.fold(_history), ...grants].any(
      (rule) =>
          rule['effect'] == 'deny' &&
          (matches(rule, resource.toJson(), role, name, fold) ||
              _deniesUnderlying(rule, name, resource)),
    );
  }

  @override
  List<String> offers(Json decision) => [
    'once',
    if (bounded(decision['resource'])) ...[
      'session',
      if (options.agent == null &&
          (rules != null || options.storedRules != null))
        'workspace',
    ],
  ];
  Json _grant(String name, Json decision, Json call) => {
    'role': role,
    'effect': 'allow',
    'tool': name,
    'toolMajor': tools[name]!.metaFor(name).major,
    'scope': ruleScope(decision['resource']),
    'toolCallId': call['toolCallId'],
    'source': 'approval',
    'sessionId': call['sessionId'],
  };

  @override
  Future<Json> grantBinding(String name, Json decision, Json call) async => {
    'grantWorkspace': workspaceId,
    'grantFingerprint': RuleStore.grantFingerprint(
      _grant(name, decision, call),
    ),
    'ruleSource':
        rules?.identity ?? await options.storedRules!.identity(create: true),
  };

  @override
  FutureOr<Json> persist(String answer, String name, Json decision, Json call) {
    if (answer == 'once') return {};
    if (!offers(decision).contains(answer)) throw ToolFailure('invalidScope');
    final rule = _grant(name, decision, call);
    if (answer == 'workspace' && options.storedRules != null) {
      return options.storedRules!
          .add(rule, call['operationId'] ?? newId())
          .then((row) => <String, dynamic>{'ruleId': row['ruleId']});
    }
    if (answer == 'workspace')
      return {
        'ruleId': rules!.add(rule, call['operationId'] ?? newId())['ruleId'],
      };
    final grant = {'type': 'grantRecorded', 'grantId': newId(), ...rule};
    record(grant);
    grants.add(grant);
    return {'grantId': grant['grantId']};
  }

  @override
  Future<void> beforeExecution(Json call) async {
    options.agent?.checkAuthority();
    await check?.call(call);
    await refresh(call['name'] ?? '', call['arguments'] ?? const {});
  }

  @override
  Json snapshot() {
    final snapshot = <String, dynamic>{
      'snapshotVersion': 1,
      'workspace': workspaceId,
      'principal': Principal.agent(role).toJson(),
      'host': {
        'platform': Platform.operatingSystem,
        'dartVersion': Platform.version.split(' ').first,
      },
      'model': {
        for (final k in [
          'mode',
          'profile',
          'model',
          'provider',
          'connection',
          'stream',
          'adapter',
          'endpointKind',
        ])
          if (options.model[k] is String) k: options.model[k],
        for (final k in ['contextWindow', 'maxOutputTokens'])
          if (options.model[k] is int) k: options.model[k],
        if (options.model['endpointOrigin'] != null)
          'endpointOrigin': Uri.parse(options.model['endpointOrigin']).origin,
      },
      'policy': {
        'permissionMode': permissionMode,
        'matrix': {
          for (final effect in ['read', 'write', 'exec'])
            effect: modeVerdict(
              permissionMode,
              effect,
              workspaceEdit: effect == 'write',
            ),
        },
        'decisionSource': options.decisionSource,
        'blocklist': (_commands?.blocklist ?? defaultBlocklist).toList()
          ..sort(),
        'blocklistNote': 'Applies to direct executables only.',
        'denyCaseFolding': fold,
        'ruleStore': {
          'available': rules != null || options.storedRules != null,
          if (options.storedRules != null) ...{
            'revision': _storedRows.length,
            'activeRuleIds': RuleStore.fold(
              _storedRows,
            ).map((r) => r['ruleId']).toList(),
          },
          if (rules != null) ...{
            'path': rules!.file.parent.path,
            'revision': rules!.history().length,
            'activeRuleIds': rules!.list().map((r) => r['ruleId']).toList(),
          },
        },
        'sessionGrantIds': grants.map((g) => g['grantId']).toList(),
      },
      'tools': [for (final e in tools.entries) e.value.metaFor(e.key).toJson()],
      if (_commands != null)
        'command': {
          'osIsolation': commands.sandbox.toJson(),
          'guards': [
            'workspacePathResolution',
            'symlinkRejection',
            'cwdContainment',
            'environmentAllowlist',
            'executableResolution',
            'blocklist',
          ],
          'cleanupMethod': Platform.isWindows ? 'taskkillTree' : 'processGroup',
          'environmentNames': commands.environment.keys.toList()..sort(),
          'limits': {
            'defaultTimeoutMs': 600000,
            'maxTimeoutMs': 3600000,
            'resultTailBytes': 16384,
            'spoolCapBytes': 8388608,
          },
        },
    };
    return {
      ...snapshot,
      'at': DateTime.now().toUtc().toIso8601String(),
      'digest': digest(snapshot),
    };
  }
}

List<Json> sessionGrants(List<Json> history) {
  final revoked = history
      .where((e) => e['type'] == 'grantRevoked')
      .map((e) => e['grantId'])
      .toSet();
  return history
      .where(
        (e) => e['type'] == 'grantRecorded' && !revoked.contains(e['grantId']),
      )
      .toList();
}

HarnessPolicy createPolicy(
  PolicyOptions options,
  Workspace workspace,
  Directory? store,
  Directory session,
  List<Json> history,
  void Function(Json) record, {
  Future<void> Function(Json)? check,
  CommandJobs? sessionJobs,
  JobEventSink? recordBackgroundEvent,
}) {
  final home =
      options.policyHome ??
      (store == null ? null : Directory(p.join(store.path, 'policy')));
  final commands = CommandTools(
    workspace,
    Directory(p.join(session.path, 'jobs')),
    blocklist: {...defaultBlocklist, ...options.block},
    passEnv: options.passEnv,
    filterOutput: options.filterOutput,
    sessionJobs: sessionJobs,
    recordBackgroundEvent: recordBackgroundEvent,
    sandbox: options.sandbox,
    privatePaths: [
      if (home != null) home.path,
      if (store != null) store.path,
      session.path,
      ...options.privatePaths,
    ],
  );
  final gate = HarnessPolicy(
    options,
    workspace,
    commands,
    home == null || options.storedRules != null
        ? null
        : RuleStore(home, workspace.root),
    {...workspace.tools(writable: true), ...commands.tools()},
    sessionGrants(history),
    record,
    check: check,
    sessionScope: session.path,
  );
  _registerCapabilities(gate);
  return gate;
}

void _registerCapabilities(HarnessPolicy gate) {
  if (gate.options.agent case final agent?) {
    gate.tools.removeWhere((name, tool) => !agent.allowsTool(name, tool));
  }
  for (final entry
      in (gate.options.capabilities?.call(gate) ?? <String, Tool>{}).entries) {
    if (gate.options.agent?.allowsTool(entry.key, entry.value) == false)
      continue;
    if (gate.tools.containsKey(entry.key) ||
        const {'ask_user', 'history_search'}.contains(entry.key)) {
      throw StateError('Capability collides with a built-in tool');
    }
    if (entry.value.resolveCapability == null) {
      throw StateError('A registered capability requires a resource resolver');
    }
    gate.tools[entry.key] = entry.value;
  }
}
