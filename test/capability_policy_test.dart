import 'dart:io';

import 'package:flutter_agent_harness/capability.dart';
import 'package:flutter_agent_harness/local_capabilities.dart';
import 'package:flutter_agent_harness/policy_host.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/workspace.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory root, work, state;
  late Workspace workspace;
  late LocalCapabilities sources;

  setUp(() {
    root = Directory.systemTemp.createTempSync('capability-policy-');
    work = Directory(p.join(root.path, 'work'))..createSync();
    state = Directory(p.join(root.path, 'state'))..createSync();
    workspace = Workspace(work);
    File(p.join(work.path, 'skills', 'example', 'SKILL.md'))
      ..createSync(recursive: true)
      ..writeAsStringSync(
        '---\nname: example\ndescription: Private header\n---\nPrivate guidance\n',
      );
    sources = LocalCapabilities({
      'skills': {'example': 'skills/example'},
      'mcp': {
        'missing': {'executable': 'no-such-fixture'},
      },
    }, environment: {});
  });
  tearDown(() => root.deleteSync(recursive: true));

  HarnessPolicy makePolicy({
    String role = 'coding',
    String tier = 'safe',
    Map<String, Tool> Function(HarnessPolicy)? capabilities,
  }) => createPolicy(
    PolicyOptions(
      role: role,
      tier: tier,
      capabilities: capabilities ?? sources.tools,
    ),
    workspace,
    state,
    state,
    [],
    (_) {},
  );

  Future<Json> call(
    String name,
    Json args,
    Map<String, Tool> tools, {
    HarnessPolicy? gate,
    Future<bool> Function(Json)? approval,
  }) async {
    final log = MemoryLog();
    await Run(
      log: log,
      policy: gate,
      approve: approval,
      tools: tools,
      model: (history, _) async => history.last['role'] == 'tool'
          ? Reply.answer('done')
          : Reply.call(name, args),
    ).execute('test');
    return log.events.singleWhere(
      (row) => row['type'] == 'toolFinished',
    )['result'];
  }

  test(
    'restricted roles have no opaque sources and cannot reuse coding tools',
    () async {
      final reviewer = makePolicy(role: 'reviewer', tier: 'yolo');
      final coding = makePolicy();
      expect(reviewer.tools, contains('read_file'));
      expect(reviewer.tools, isNot(contains('capability_discover')));
      expect(reviewer.tools, isNot(contains('mcp_invoke')));
      final result = await call(
        'skill_activate',
        {'id': 'skills:example'},
        coding.tools,
        gate: reviewer,
        approval: (_) async => fail('role rejection must precede approval'),
      );
      expect(result['reason'], 'roleDenied');
    },
  );

  test('path deny hides the header and blocks Skill activation', () async {
    final gate = makePolicy(tier: 'yolo');
    gate.rules!.add({
      'effect': 'deny',
      'tool': 'read_file',
      'scope': {
        'kind': 'path',
        'path': 'skills/example/SKILL.md',
        'match': 'exact',
      },
    }, newId());
    final metadata = await call(
      'capability_discover',
      {},
      gate.tools,
      gate: gate,
    );
    expect(metadata.toString(), isNot(contains('Private header')));
    final result = await call(
      'skill_activate',
      {'id': 'skills:example'},
      gate.tools,
      gate: gate,
    );
    expect(result['reason'], 'skillDenied');
  });

  test(
    'native capabilities require policy and receive host-bound invocation identity',
    () async {
      CapabilityInvocation? invocation;
      var executions = 0;
      final native = Tool(
        (_) => fail('expected the async handler'),
        meta: const ToolMeta('scoped', '1.0.0', SideEffect.write),
        resolveCapability: (_) =>
            CapabilityResource('native:scoped', 'scope-revision'),
        start: (_, context) async {
          invocation = context.invocation;
          executions++;
          return {'status': 'ok'};
        },
      );
      final gate = makePolicy(capabilities: (_) => {'scoped': native});
      expect(
        (await call('scoped', {}, gate.tools))['reason'],
        'capabilityPolicyRequired',
      );
      expect(executions, 0);
      expect(
        (await call(
          'scoped',
          {},
          gate.tools,
          gate: gate,
          approval: (event) async {
            expect(event['resource']['id'], 'native:scoped');
            expect(event['offers'], ['once']);
            return true;
          },
        ))['status'],
        'ok',
      );
      expect(invocation?.workspace, workspace.root);
      expect(invocation?.role, 'coding');
      expect(invocation?.toolCallId, isNotEmpty);
      expect(invocation?.runId, isNotEmpty);
      expect(invocation?.sessionId, isNotEmpty);
      expect(executions, 1);
    },
  );

  test(
    'existing command denies apply to capabilities that launch processes',
    () async {
      const name = 'exec_capability';
      final native = Tool(
        (_) => fail('denied command ran'),
        meta: const ToolMeta(name, '1.0.0', SideEffect.exec),
        resolveCapability: (_) => CapabilityResource(
          'native:exec',
          '1',
          command: {
            'kind': 'command',
            'executable': 'fixture',
            'argsPrefix': [],
          },
        ),
      );
      final gate = makePolicy(
        tier: 'yolo',
        capabilities: (_) => {name: native},
      );
      gate.rules!.add({
        'effect': 'deny',
        'tool': 'run_command',
        'scope': {'kind': 'any'},
      }, newId());
      final result = await call(name, {}, gate.tools, gate: gate);
      expect(result['status'], 'denied');
      expect(result['code'], 'ruleDeny');
    },
  );

  test('unknown policy resource kinds and collisions fail closed', () async {
    final tool = Tool((_) => fail('untyped extension ran'));
    final gate = makePolicy(tier: 'yolo');
    final result = await call('unknown', {}, {'unknown': tool}, gate: gate);
    expect(result['reason'], 'unknownResource');
    expect(
      () => makePolicy(capabilities: (_) => {'read_file': tool}),
      throwsStateError,
    );
  });
}
