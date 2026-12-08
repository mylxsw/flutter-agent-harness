import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'capability.dart';
import 'command.dart';
import 'policy.dart';
import 'rules.dart';
import 'runtime.dart';
import 'sandbox.dart';
import 'workspace.dart';

String digest(Json value) {
  dynamic sorted(dynamic v) {
    if (v is List) return v.map(sorted).toList();
    if (v is Map)
      return {for (final k in (v.keys.toList()..sort())) k: sorted(v[k])};
    return v;
  }

  return sha256.convert(utf8.encode(jsonEncode(sorted(value)))).toString();
}

class PolicyOptions {
  final CommandOutputFilter? filterOutput;
  final Map<String, Tool> Function(HarnessPolicy)? capabilities;
  final String tier, role, decisionSource;
  final Directory? policyHome;
  final SandboxVerification? sandbox;

  /// Require shell and local subprocess tools to honor the selected sandbox.
  final bool enforceSandbox;
  final Iterable<String> privatePaths;
  final Set<String> passEnv, block;
  final Json model;
  final Future<String> Function(Json)? decide;
  final Future<ApprovalDecision> Function(Json)? decideWithReason;
  PolicyOptions({
    this.filterOutput,
    this.capabilities,
    String tier = 'safe',
    this.role = 'coding',
    this.policyHome,
    this.sandbox,
    this.enforceSandbox = false,
    this.privatePaths = const [],
    this.passEnv = const {},
    this.block = const {},
    this.model = const {'mode': 'scripted'},
    this.decisionSource = 'prompt',
    this.decide,
    this.decideWithReason,
  }) : tier = parseTier(tier);
}

class HarnessPolicy implements PolicyGate, ConnectedToolRegistry {
  Future<Map<String, Tool>> Function()? refreshConnectedTools;
  @override
  Future<Map<String, Tool>> connectedTools() async {
    final connected = await refreshConnectedTools?.call() ?? {};
    tools.removeWhere((_, tool) => tool is ConnectedTool);
    connected.removeWhere((name, _) => tools.containsKey(name));
    tools.addAll(connected);
    return connected;
  }

  final PolicyOptions options;
  final Workspace workspace;
  final CommandTools commands;
  final RuleStore? rules;
  final Map<String, Tool> tools;
  final List<Json> grants;
  final void Function(Json) record;
  final Future<void> Function(Json)? check;
  late String _tier = options.tier;
  int tighteningRevision = 0;
  String get tier => _tier;
  set tier(String value) {
    const order = ['safe', 'semi_auto', 'yolo'];
    parseTier(value);
    if (order.indexOf(value) < order.indexOf(_tier)) tighteningRevision++;
    _tier = value;
  }

  HarnessPolicy(
    this.options,
    this.workspace,
    this.commands,
    this.rules,
    this.tools,
    this.grants,
    this.record, {
    this.check,
  });
  @override
  String get role => options.role;
  bool get fold => Platform.isMacOS || Platform.isWindows;
  Json resource(String name, Json args) {
    if (name == 'ask_user') return {'kind': 'question'};
    if (const {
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
        if (const {'write_file', 'edit_file', 'delete_file'}.contains(name))
          'sandbox': commands.sandbox.verified,
      };
    } catch (_) {
      throw ToolFailure('outsideWorkspace');
    }
  }

  @override
  Json decision(String name, Tool tool, Json args) =>
      simulate(name, tool, args);
  Json simulate(String name, Tool tool, Json args, {Json? hypothetical}) {
    final capability = tool.resolveCapability?.call(args);
    if (capability != null && !capability.roles.contains(role)) {
      throw ToolFailure('roleDenied');
    }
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
    final rows = rules?.history() ?? <Json>[];
    final active = [
      ...RuleStore.fold(rows),
      ...grants,
      if (hypothetical != null) {...hypothetical, 'hypothetical': true},
    ];
    final command = capability?.command;
    final decision = evaluate(
      tier,
      role,
      name,
      tool.metaFor(name).sideEffect.name,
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
      blocklist: commands.blocklist,
    );
    if (options.enforceSandbox &&
        decision['verdict'] != 'deny' &&
        commands.sandbox.policy.mode != SandboxMode.dangerFullAccess) {
      final reason = switch ((tool.metaFor(name).sideEffect, target['kind'])) {
        (SideEffect.write, _)
            when commands.sandbox.policy.mode == SandboxMode.readOnly =>
          'readOnly',
        (_, 'command' || 'shell') when !commands.sandbox.verified =>
          'sandboxUnavailable',
        _ when command != null => 'unsandboxedCapability',
        _ => null,
      };
      if (reason != null) {
        decision['verdict'] = 'deny';
        decision['deciding'] = {'code': reason};
      }
    }
    if (capability?.requiresApproval == true &&
        decision['verdict'] == 'allow') {
      decision['verdict'] = 'ask';
      decision['deciding'] = {'code': 'capabilityConsent'};
    }
    if (capability?.trustedSkill == true && decision['verdict'] != 'deny') {
      decision['verdict'] = tier == 'safe' ? 'ask' : 'allow';
      decision['deciding'] = {
        'code': tier == 'safe' ? 'capabilityConsent' : 'trustedSkill',
      };
    }
    if (target['kind'] == 'job' && decision['verdict'] != 'deny') {
      decision['verdict'] = 'allow';
      decision['deciding'] = {'code': 'ownJob'};
    }
    return {
      ...decision,
      if (capability?.launchPreview != null)
        'launchPreview': capability!.launchPreview,
      'principal': Principal.agent(role).toJson(),
      'workspace': workspace.root,
      'ruleStore': rules?.file.path,
      'tierRevision': tighteningRevision,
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
        'workspace': workspace.root,
        'role': role,
        'tool': name,
        'toolVersion': tool.metaFor(name).version,
        'resource': target,
        if (path != null) 'readPath': path,
        if (command != null) 'command': command,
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

  /// Metadata visibility respects the same role and explicit deny rules.
  bool canDiscover(String name, CapabilityResource resource) {
    if (!resource.roles.contains(role)) return false;
    return ![...RuleStore.fold(rules?.history() ?? []), ...grants].any(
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
      if (rules != null) 'workspace',
    ],
  ];
  @override
  Json persist(String answer, String name, Json decision, Json call) {
    if (answer == 'once') return {};
    if (!offers(decision).contains(answer)) throw ToolFailure('invalidScope');
    final rule = {
      'role': role,
      'effect': 'allow',
      'tool': name,
      'toolMajor': tools[name]!.metaFor(name).major,
      'scope': ruleScope(decision['resource']),
      'toolCallId': call['toolCallId'],
      'source': 'approval',
      'sessionId': call['sessionId'],
    };
    if (answer == 'workspace')
      return {'ruleId': rules!.add(rule, newId())['ruleId']};
    final grant = {'type': 'grantRecorded', 'grantId': newId(), ...rule};
    record(grant);
    grants.add(grant);
    return {'grantId': grant['grantId']};
  }

  @override
  Future<void> beforeExecution(Json call) async {
    await check?.call(call);
  }

  @override
  Json snapshot() {
    final snapshot = <String, dynamic>{
      'snapshotVersion': 1,
      'workspace': workspace.root,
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
        'tier': tier,
        'matrix': {
          'read': 'allow',
          'write':
              tier == 'yolo' || tier == 'semi_auto' && commands.sandbox.verified
              ? 'allow'
              : 'ask',
          'exec': tier == 'yolo' ? 'allow' : 'ask',
        },
        'decisionSource': options.decisionSource,
        'blocklist': commands.blocklist.toList()..sort(),
        'blocklistNote': 'Applies to direct executables only.',
        'denyCaseFolding': fold,
        'ruleStore': {
          'available': rules != null,
          if (rules != null) ...{
            'path': rules!.file.parent.path,
            'revision': rules!.history().length,
            'activeRuleIds': rules!.list().map((r) => r['ruleId']).toList(),
          },
        },
        'sessionGrantIds': grants.map((g) => g['grantId']).toList(),
      },
      'tools': [for (final e in tools.entries) e.value.metaFor(e.key).toJson()],
      'command': {
        'osIsolation': commands.sandbox.toJson(),
        'guards': [
          'workspacePathResolution',
          'symlinkRejection',
          'cwdContainment',
          if (!commands.sandbox.verified) 'argumentPathHeuristic',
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
    home == null ? null : RuleStore(home, workspace.root),
    {...workspace.tools(writable: true), ...commands.tools()},
    sessionGrants(history),
    record,
    check: check,
  );
  for (final entry
      in (options.capabilities?.call(gate) ?? <String, Tool>{}).entries) {
    if (gate.tools.containsKey(entry.key) ||
        const {'ask_user', 'history_search'}.contains(entry.key)) {
      throw StateError('Capability collides with a built-in tool');
    }
    if (entry.value.resolveCapability == null) {
      throw StateError('A registered capability requires a resource resolver');
    }
    gate.tools[entry.key] = entry.value;
  }
  return gate;
}
