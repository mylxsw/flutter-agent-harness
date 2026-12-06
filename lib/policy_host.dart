import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'command.dart';
import 'policy.dart';
import 'rules.dart';
import 'runtime.dart';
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
  final String tier, role, decisionSource;
  final Directory? policyHome;
  final Set<String> passEnv, block;
  final Json model;
  final Future<String> Function(Json)? decide;
  final Future<ApprovalDecision> Function(Json)? decideWithReason;
  PolicyOptions({
    this.filterOutput,
    String tier = 'safe',
    this.role = 'coding',
    this.policyHome,
    this.passEnv = const {},
    this.block = const {},
    this.model = const {'mode': 'scripted'},
    this.decisionSource = 'prompt',
    this.decide,
    this.decideWithReason,
  }) : tier = parseTier(tier);
}

class HarnessPolicy implements PolicyGate {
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
    if (name == 'history_search') return {'kind': 'history'};
    if (name == 'run_command') return commands.resolve(args);
    if (name == 'job_status' || name == 'job_cancel') {
      if (!commands.jobs.containsKey(args['jobId']))
        throw ToolFailure('unknownJob');
      return {'kind': 'job', 'jobId': args['jobId']};
    }
    try {
      return {
        'kind': 'path',
        'path': workspace.relative(
          workspace.resolve(
            name == 'list_dir' || name == 'search_text'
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
    final target = resource(name, args);
    final rows = rules?.history() ?? <Json>[];
    final decision = evaluate(
      tier,
      role,
      name,
      tool.metaFor(name).sideEffect.name,
      target,
      [
        ...RuleStore.fold(rows),
        ...grants,
        if (hypothetical != null) {...hypothetical, 'hypothetical': true},
      ],
      foldCase: fold,
      major: tool.metaFor(name).major,
      blocklist: commands.blocklist,
    );
    if (target['kind'] == 'job' && decision['verdict'] != 'deny') {
      decision['verdict'] = 'allow';
      decision['deciding'] = {'code': 'ownJob'};
    }
    return {
      ...decision,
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
        'argumentsSha256': digest(args),
      }),
    };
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
          'write': tier == 'safe' ? 'ask' : 'allow',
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
        'osIsolation': isolation,
        'guards': [
          'workspacePathResolution',
          'symlinkRejection',
          'cwdContainment',
          'argumentPathHeuristic',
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
  );
  return HarnessPolicy(
    options,
    workspace,
    commands,
    home == null ? null : RuleStore(home, workspace.root),
    {...workspace.tools(writable: true), ...commands.tools()},
    sessionGrants(history),
    record,
    check: check,
  );
}
