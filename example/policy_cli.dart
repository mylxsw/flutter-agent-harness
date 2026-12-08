import 'dart:convert';
import 'providers.dart';
import 'dart:io';
import 'package:flutter_agent_harness/command.dart';
import 'package:flutter_agent_harness/durable.dart';
import 'package:flutter_agent_harness/policy.dart';
import 'package:flutter_agent_harness/policy_host.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:flutter_agent_harness/sandbox.dart';
import 'package:flutter_agent_harness/workspace.dart';
import 'package:path/path.dart' as p;

PolicyOptions policyOptions(
  Map<String, String> o, {
  Future<String> Function(Json)? decide,
}) {
  Set<String> names(String key) => o[key]?.split(',').toSet() ?? {};
  final live = o['--model'] == 'live';
  return PolicyOptions(
    permissionMode: o['--permission-mode'] ?? 'default',
    role: o['--role'] ?? 'coding',
    policyHome: o['--policy-home'] == null
        ? null
        : Directory(o['--policy-home']!),
    passEnv: names('--pass-env'),
    block: names('--block'),
    decisionSource: o['--decision'] ?? 'prompt',
    decide: decide,
    model: {
      'mode': o['--model'] ?? 'scripted',
      if (o['--stream'] != null) 'stream': o['--stream'],
      if (o['--context-window'] != null)
        'contextWindow': int.parse(o['--context-window']!),
      if (o['--max-output-tokens'] != null)
        'maxOutputTokens': int.parse(o['--max-output-tokens']!),
      if (live) ...describeProvider(o['--provider'] ?? 'openai'),
    },
  );
}

Future<bool> policyAction(
  String action,
  String? sub,
  Map<String, String> o,
  SessionStore? store,
) async {
  String need(String k) => o[k] ?? (throw FormatException('Missing $k'));
  void output(Json j) => print(jsonEncode(j));
  if (action == 'capabilities') {
    final workspace = Workspace(
      Directory(o['--workspace'] ?? Directory.current.path),
    );
    output({
      ...capabilities,
      'osIsolation': SandboxVerification.detect(
        SandboxPolicy(workspace.root),
      ).toJson(),
    });
    return true;
  }
  if (!['config', 'policy', 'rules', 'permission-mode'].contains(action))
    return false;
  final dir = o['--session'] != null
      ? Directory(o['--session']!)
      : o['--id'] == null
      ? null
      : store?.resolveId(need('--id'));
  final history = dir == null ? <Json>[] : Session.history(dir).toList();
  if (action == 'permission-mode') {
    final permissionMode = parsePermissionMode(need('--set'));
    final turn = history
        .where((e) => e['type'] == 'runStarted')
        .lastOrNull?['runId'];
    if (dir == null || turn == null || !SessionWriter.active(dir)) {
      print('No active turn');
      return true;
    }
    final req = o['--request-id'] ?? newId();
    final folder = Directory(p.join(dir.path, 'control'))..createSync();
    final temp = File(p.join(folder.path, newId()))
      ..writeAsStringSync(
        jsonEncode({'permissionMode': permissionMode, 'requestId': req}),
        flush: true,
      );
    temp.renameSync(
      p.join(folder.path, 'permissionMode-$turn-${digest({'id': req})}'),
    );
    print('Permission mode change requested for turn $turn');
    return true;
  }
  if (action == 'config' && dir != null) {
    final snap = history
        .where(
          (e) =>
              e['type'] == 'configSnapshot' &&
              (o['--turn'] == null || o['--turn'] == e['runId']),
        )
        .lastOrNull;
    if (snap == null) throw FormatException('No configuration snapshot');
    output(snap);
    return true;
  }
  if (action == 'policy' && sub == 'explain') {
    final rows = history
        .where((e) => e['toolCallId'] == need('--call'))
        .toList();
    if (rows.isEmpty) throw FormatException('Unknown call');
    Json? event(String type) => rows.where((e) => e['type'] == type).lastOrNull;
    final policy = rows.where((e) => e['type'] == 'policyEvaluated');
    final proposal = policy.where((e) => e['phase'] == 'proposal').firstOrNull;
    final execution = policy.where((e) => e['phase'] == 'execution').lastOrNull;
    final approval = event('approvalDecided'),
        request = event('approvalRequested');
    final meta = event('toolProposed')?['tool'];
    Json? verdict(Json? row) => row == null
        ? null
        : {
            for (final k in [
              'verdict',
              'deciding',
              'matches',
              'basis',
              'stale',
            ])
              if (row.containsKey(k)) k: row[k],
          };
    final name = rows.first['name'];
    output({
      'toolCallId': need('--call'),
      'tool': meta == null ? name : '$name@${meta['version']}',
      'sideEffect': meta?['sideEffect'],
      'principal': proposal?['principal'],
      'permissionMode': proposal?['permissionMode'],
      'resource': proposal?['resource'],
      'proposal': verdict(proposal),
      'execution': verdict(execution),
      'approval': approval == null
          ? null
          : {
              'offers': request?['offers'],
              'answer': approval['approved'] == false
                  ? 'deny'
                  : approval['grant'] ?? 'once',
              for (final key in ['ruleId', 'grantId'])
                if (approval.containsKey(key)) key: approval[key],
            },
      'outcome': event('toolFinished')?['result'],
      'isolation': event('toolStarted')?['isolation'],
      'sequences': rows.map((e) => e['sequence']).toList(),
    });
    return true;
  }
  if (action == 'rules' && sub == 'revoke' && o['--grant'] != null) {
    if (dir == null) throw FormatException('Supply --id or --session');
    output(
      await DurableSession(
        dir,
        store: store,
      ).revokeGrant(need('--grant'), o['--request-id'] ?? newId()),
    );
    return true;
  }
  final path =
      o['--workspace'] ??
      history.where((e) => e['workspace'] != null).lastOrNull?['workspace'];
  if (path == null) throw FormatException('Supply --workspace');
  final workspace = Workspace(Directory(path));
  final recorded = history
      .where((e) => e['workspace'] != null)
      .firstOrNull?['workspace'];
  if (recorded != null && workspace.root != recorded)
    throw FormatException('Workspace differs from recorded path');
  final gate = createPolicy(
    policyOptions(o),
    workspace,
    store?.directory,
    dir ??
        Directory(p.join(Directory.systemTemp.path, 'harness-policy-preview')),
    history,
    (_) {},
  );
  if (action == 'config') {
    output(gate.snapshot());
    return true;
  }
  if (action == 'policy' && sub == 'simulate') {
    final name = need('--tool'),
        tool = gate.tools[name] ?? (throw FormatException('Unknown tool'));
    final arguments = jsonDecode(need('--arguments')) as Json;
    final decision = gate.simulate(
      name,
      tool,
      arguments,
      hypothetical: o['--with-rule'] == null
          ? null
          : jsonDecode(need('--with-rule')),
    );
    output({
      ...decision,
      if (o.containsKey('--non-interactive') && decision['verdict'] == 'ask')
        'nonInteractive': 'denied',
    });
    return true;
  }
  final rules =
      gate.rules ?? (throw FormatException('Supply --store or --policy-home'));
  final req = o['--request-id'] ?? newId();
  if (action == 'rules' && sub == 'list') {
    for (final row in rules.list(all: o.containsKey('--all'))) output(row);
    for (final grant in gate.grants) output(grant);
    return true;
  }
  if (action == 'rules' && sub == 'revoke') {
    output(rules.revoke(need('--rule'), req));
    return true;
  }
  if (action == 'rules' && sub == 'add') {
    final name = o['--tool'], effect = o['--effect'] ?? 'allow';
    if (!['allow', 'deny'].contains(effect) ||
        name != null && !gate.tools.containsKey(name))
      throw FormatException('Invalid rule');
    final unscoped = !o.containsKey('--path') && !o.containsKey('--command');
    final scope = name == null || unscoped && effect == 'deny'
        ? {'kind': 'any'}
        : gate.resource(name, switch (name) {
            'run_command' => {
              'executable': need('--command'),
              'args': jsonDecode(o['--args'] ?? '[]'),
              'cwd': o['--cwd'] ?? '.',
            },
            'run_shell' => {
              'command': need('--command'),
              'cwd': o['--cwd'] ?? '.',
            },
            _ => {'path': need('--path')},
          });
    if (o.containsKey('--prefix')) {
      if (scope['kind'] != 'path' || scope['path'] == '.' && effect != 'deny')
        throw FormatException('Invalid path prefix');
      if (scope['path'] == '.') {
        scope.clear();
        scope['kind'] = 'any';
      } else {
        scope['match'] = 'prefix';
        scope['path'] = "${scope['path']}/";
      }
    }
    if (effect == 'allow' && !bounded(scope))
      throw FormatException('Unbounded allow scope');
    final rule = {
      'tool': name,
      'role': effect == 'allow' ? gate.role : o['--role'],
      'effect': effect,
      'toolMajor': 1,
      'scope': ruleScope(scope),
      'source': 'cli',
    };
    output(
      o.containsKey('--dry-run')
          ? {
              ...rule,
              'wouldSave': true,
              'simulation': evaluate(
                gate.permissionMode,
                gate.role,
                name ?? 'read_file',
                gate.tools[name]?.metaFor(name!).sideEffect.name ?? 'read',
                scope,
                [...rules.list(), rule],
              ),
            }
          : rules.add(rule, req),
    );
    return true;
  }
  throw FormatException('Unknown $action command');
}
