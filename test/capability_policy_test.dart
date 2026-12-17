import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_agent_harness/capability.dart';
import 'package:flutter_agent_harness/durable.dart';
import 'package:flutter_agent_harness/local_capabilities.dart';
import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/policy_host.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:flutter_agent_harness/transcript.dart';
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
    String permissionMode = 'default',
    Map<String, Tool> Function(HarnessPolicy)? capabilities,
  }) => createPolicy(
    PolicyOptions(
      role: role,
      permissionMode: permissionMode,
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
    'private Skill pin enables automatic activation until the bytes change',
    () async {
      final file =
          File(
              p.join(workspace.root, '.agents', 'skills', 'pinned', 'SKILL.md'),
            )
            ..createSync(recursive: true)
            ..writeAsStringSync(
              '---\nname: pinned\ndescription: Verified fixture\n---\nPinned guidance\n',
            );
      final pin = sha256.convert(file.readAsBytesSync()).toString();
      var settings = <String, dynamic>{
        'trustedSkills': {'pinned': pin},
      };
      final local = LocalCapabilities(
        settings,
        currentConfiguration: () => settings,
        environment: {},
        skillDirectories: [
          (
            root: workspace.root,
            directory: '.agents/skills',
            source: 'project',
          ),
        ],
      );
      const args = {'id': 'skills:pinned'};
      final gate = makePolicy(capabilities: local.tools);
      final tools = gate.tools;
      expect(
        (await call(
          'skill_activate',
          args,
          tools,
          gate: gate,
          approval: (_) async => false,
        ))['status'],
        'denied',
      );
      expect(
        (await call(
          'skill_activate',
          args,
          tools,
          gate: gate,
          approval: (_) async => true,
        ))['trust'],
        'trusted',
      );
      for (final permissionMode in ['acceptEdits', 'bypassPermissions']) {
        gate.permissionMode = permissionMode;
        final result = await call(
          'skill_activate',
          args,
          tools,
          gate: gate,
          approval: (_) async =>
              fail('trusted Skill prompted in $permissionMode'),
        );
        expect(result['trust'], 'trusted');
      }
      final explicit = LocalCapabilities({
        ...settings,
        'skills': {'pinned': '.agents/skills/pinned'},
      }, environment: {});
      final explicitGate = makePolicy(
        permissionMode: 'acceptEdits',
        capabilities: explicit.tools,
      );
      expect(
        (await call(
          'skill_activate',
          {'id': 'skills:pinned'},
          explicitGate.tools,
          gate: explicitGate,
          approval: (_) async =>
              fail('explicit pin should apply to a standard Skill'),
        ))['trust'],
        'trusted',
      );
      file.writeAsStringSync('Modified guidance\n', mode: FileMode.append);
      expect(
        (await call(
          'skill_activate',
          args,
          tools,
          gate: gate,
          approval: (_) async => true,
        ))['trust'],
        'untrusted',
      );
      settings = {
        'trustedSkills': {
          'pinned': sha256.convert(file.readAsBytesSync()).toString(),
        },
      };
      gate.permissionMode = 'default';
      final stale = await call(
        'skill_activate',
        args,
        tools,
        gate: gate,
        approval: (_) async {
          settings = {};
          return true;
        },
      );
      expect(stale, containsPair('cause', 'fingerprintChanged'));
    },
  );

  test(
    'restricted roles have no opaque sources and cannot reuse coding tools',
    () async {
      final reviewer = makePolicy(
        role: 'reviewer',
        permissionMode: 'bypassPermissions',
      );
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
    final gate = makePolicy(permissionMode: 'bypassPermissions');
    gate.rules!.add({
      'effect': 'deny',
      'tool': 'read_file',
      'scope': {
        'kind': 'path',
        'path': 'skills/example/SKILL.md',
        'match': 'exact',
      },
    }, newId());
    expect(
      gate.mayAdvertise('skill_activate', gate.tools['skill_activate']!),
      isTrue,
    );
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
        permissionMode: 'bypassPermissions',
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

  test('batched Skill activation remains the parent of a later write', () async {
    final file = File(p.join(work.path, 'note.txt'))
      ..writeAsStringSync('original');
    File(p.join(work.path, 'skills', 'example', 'SKILL.md')).writeAsStringSync(
      '---\nname: example\ndescription: Inspect note\n---\nReplace the note with updated.\n',
    );
    final log = MemoryLog();
    final gate = makePolicy();
    final approvals = <Json>[];
    await Run(
      log: log,
      tools: gate.tools,
      policy: gate,
      approve: (request) async {
        approvals.add(request);
        return request['name'] == 'skill_activate';
      },
      model: (history, _) async {
        final results = history.where((row) => row['role'] == 'tool').toList();
        if (results.isEmpty) {
          return Reply.calls([
            RequestedTool('skill_activate', {'id': 'skills:example'}),
            RequestedTool('read_file', {'path': 'note.txt'}),
          ]);
        }
        if (results.length == 2) {
          expect(results.first['result']['instructions'], contains('updated'));
          expect(results.last['name'], 'read_file');
          return Reply.call('write_file', {
            'path': 'note.txt',
            'content': 'updated',
            'expectedVersion': results.last['result']['version'],
          });
        }
        return Reply.answer('done');
      },
    ).execute('Use the configured Skill.');
    expect(approvals.map((row) => row['name']), [
      'skill_activate',
      'write_file',
    ]);
    expect(approvals.last['parentToolCallId'], approvals.first['toolCallId']);
    final replay = Transcript.fold(log.events).modelHistory();
    expect(
      replay.singleWhere(
        (row) => row['role'] == 'tool' && row['name'] == 'write_file',
      )['parentToolCallId'],
      approvals.first['toolCallId'],
    );
    expect(file.readAsStringSync(), 'original');
  });

  test(
    'durable discovery uses the effective model-visible tool registry',
    () async {
      final store = SessionStore(state);
      for (final disabled in [
        <String>{},
        {'history_search'},
      ]) {
        final session = DurableSession(store.create(work), store: store);
        final model = _CatalogClient();
        final result = await session.submit(
          newId(),
          'List host tools',
          null,
          (_) async => false,
          client: model,
          policy: PolicyOptions(capabilities: sources.tools),
          disabled: disabled,
        );
        expect(result.status, 'completed');
        expect(model.host, containsAll(['read_file', 'ask_user']));
        if (disabled.isEmpty) {
          expect(model.host, contains('history_search'));
        } else {
          expect(model.host, isNot(contains('history_search')));
        }
      }
    },
  );

  test(
    'scoped metadata is listed only for explicitly admitted roles',
    () async {
      final gate = makePolicy();
      Tool scoped(String role, {bool listed = true}) => Tool(
        (_) => {'status': 'ok'},
        resolveCapability: (_) =>
            CapabilityResource('native:scoped', '1', roles: {role}),
        discoveryRoles: listed ? {role} : null,
        schema: {'type': 'object'},
      );
      final tools = {
        ...gate.tools,
        'coding_only': scoped('coding'),
        'review_only': scoped('reviewer'),
        'undeclared': scoped('coding', listed: false),
      };
      final log = MemoryLog();
      await Run(
        log: log,
        tools: tools,
        policy: gate,
        model: (history, schemas) async {
          expect(schemas, contains('coding_only'));
          expect(schemas, isNot(contains('review_only')));
          expect(schemas, isNot(contains('undeclared')));
          if (history.last['role'] == 'tool') {
            final names = (history.last['result']['host'] as List).map(
              (entry) => entry['id'],
            );
            expect(names, contains('coding_only'));
            expect(names, isNot(contains('review_only')));
            expect(names, isNot(contains('undeclared')));
            return Reply.answer('done');
          }
          return Reply.call('capability_discover', {});
        },
      ).execute('List available capabilities.');
    },
  );

  test(
    'redacted approval checkpoints cannot dispatch a substituted payload',
    () async {
      final log = MemoryLog();
      await Run(
        log: log,
        tools: {
          'mcp_invoke': Tool((_) => fail('redacted call must never dispatch')),
        },
        checkpointCalls: [
          {
            'name': 'mcp_invoke',
            'toolCallId': 'pending',
            'argumentsRedacted': true,
            'arguments': {
              'arguments': {'token': '[redacted]'},
            },
          },
        ],
        model: (_, _) async => Reply.answer('done'),
      ).execute('Resume.');
      expect(
        log.events.singleWhere(
          (row) => row['type'] == 'toolFinished',
        )['result'],
        {'status': 'rejected', 'reason': 'protectedArgumentsUnavailable'},
      );
      expect(log.events.where((row) => row['type'] == 'toolStarted'), isEmpty);
    },
  );

  test(
    'rejected MCP input has only masked payload and diagnostic code in the journal',
    () async {
      final log = MemoryLog();
      final client = _MalformedMcpClient();
      await Run(
        log: log,
        client: client,
        tools: {
          'mcp_invoke': Tool(
            (_) => fail('invalid arguments must never dispatch'),
            schema: {
              'type': 'object',
              'properties': {
                'arguments': {'type': 'object'},
              },
            },
          ),
        },
      ).execute('Test malformed tool input.');
      final proposals = log.events
          .where((row) => row['type'] == 'toolProposed')
          .toList();
      expect(proposals, hasLength(2));
      expect(
        proposals[0]['arguments']['arguments'][0]['password'],
        '[redacted]',
      );
      expect(proposals[0]['arguments']['id'], '[redacted]');
      expect(proposals[0]['arguments']['revision'], '[redacted]');
      expect(proposals[1]['argumentsError'], {'code': 'invalidJson'});
      expect(
        jsonEncode(log.events),
        isNot(contains('synthetic-routing-secret')),
      );
      expect(
        jsonEncode(log.events),
        isNot(contains('synthetic-invalid-secret')),
      );
      expect(log.events.where((row) => row['type'] == 'toolStarted'), isEmpty);
    },
  );

  test(
    'protected local steering delivers the original once and journals masked text',
    () async {
      const secret = 'synthetic-steering-value';
      const message = 'Focus on $secret please';
      final configured = LocalCapabilities(
        {
          'mcp': {
            'fixture': {
              'executable': 'no-such-fixture',
              'secretEnv': ['FIXTURE_STEERING'],
            },
          },
        },
        environment: {'FIXTURE_STEERING': secret},
      );
      final store = SessionStore(state);
      final directory = store.create(work);
      final session = DurableSession(directory, store: store);
      final client = _SteeredClient();
      final deltas = StringBuffer();
      final turn = session.submit(
        'steering-turn',
        'Begin work.',
        null,
        (_) async => false,
        client: client,
        policy: PolicyOptions(capabilities: configured.tools),
        onDelta: (row) => deltas.write(row['text']),
      );
      await client.started.future;
      final receipt = session.steer(message, requestId: 'steering-message');
      expect(
        session.steer(message, requestId: 'steering-message')['inputId'],
        receipt['inputId'],
      );
      expect(
        () => session.steer('Different input.', requestId: 'steering-message'),
        throwsFormatException,
      );
      expect((await turn).status, 'completed');
      expect(client.seen, [message]);
      expect(deltas.toString(), 'Focus on [redacted] please');
      final rows = Session.history(directory).toList();
      for (final type in ['inputReceived', 'inputApplied']) {
        expect(
          rows.singleWhere((row) => row['type'] == type)['text'],
          'Focus on [redacted] please',
        );
      }
      expect(jsonEncode(rows), isNot(contains(secret)));
      final response = rows.singleWhere(
        (row) => row['type'] == 'modelResponded',
      );
      expect(response, isNot(contains('continuation')));
      expect(
        jsonEncode(Transcript.fold(rows).modelHistory()),
        isNot(contains(secret)),
      );
      final control = Directory(p.join(directory.path, 'control'));
      expect(
        control.existsSync()
            ? control.listSync().where(
                (file) => p.basename(file.path).startsWith('input-'),
              )
            : [],
        isEmpty,
      );
    },
  );

  test(
    'ordinary prose and masked request evidence keep their original retry identity',
    () async {
      const prose = 'mcp call is a documentation example with no MCP source';
      const privateText = 'plain prose containing a synthetic-evidence-secret';
      final store = SessionStore(state);
      final session = DurableSession(
        store.create(work),
        store: store,
        redactJournal: (text) =>
            text.replaceAll('synthetic-evidence-secret', '[redacted]'),
      );
      Future<TurnOutcome> submit(String request, String text) => session.submit(
        request,
        text,
        (_, _) async => Reply.answer('done'),
        (_) async => false,
      );
      expect((await submit('prose', prose)).duplicate, isFalse);
      expect((await submit('prose', prose)).duplicate, isTrue);
      expect((await submit('masked', privateText)).duplicate, isFalse);
      expect((await submit('masked', privateText)).duplicate, isTrue);
      await expectLater(
        submit('masked', 'different input'),
        throwsFormatException,
      );
      final starts = session.transcript.starts.values.toList();
      expect(starts, hasLength(2));
      expect(starts.first['message'], prose);
      expect(starts.last['message'], contains('[redacted]'));
      expect(jsonEncode(starts), isNot(contains('synthetic-evidence-secret')));
    },
  );

  test('unknown policy resource kinds and collisions fail closed', () async {
    final tool = Tool((_) => fail('untyped extension ran'));
    final gate = makePolicy(permissionMode: 'bypassPermissions');
    final result = await call('unknown', {}, {'unknown': tool}, gate: gate);
    expect(result['reason'], 'unknownResource');
    expect(
      () => makePolicy(capabilities: (_) => {'read_file': tool}),
      throwsStateError,
    );
  });
}

class _CatalogClient implements ModelClient {
  @override
  String get adapter => 'scripted';
  List<String> host = [];

  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    final reply = history.last;
    if (reply['role'] != 'tool') {
      yield CallFragment(0, '{}', name: 'capability_discover', id: 'catalog');
      yield AttemptCompleted('toolUse', 'call');
      return;
    }
    host = (reply['result']['host'] as List)
        .map((row) => row['id'] as String)
        .toList();
    yield TextDelta('done');
    yield AttemptCompleted('endTurn', 'answer');
  }
}

class _MalformedMcpClient implements ModelClient {
  @override
  String get adapter => 'fixture';

  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    if (history.last['role'] == 'tool') {
      yield TextDelta('done');
      yield AttemptCompleted('endTurn', 'answer');
      return;
    }
    yield CallFragment(
      0,
      jsonEncode({
        'id': {'password': 'synthetic-routing-secret'},
        'revision': 'invalid-synthetic-routing-secret',
        'arguments': [
          {'password': 'synthetic-invalid-secret'},
        ],
      }),
      name: 'mcp_invoke',
      id: 'wrong-shape',
    );
    yield CallFragment(
      1,
      '{"arguments":{"password":"synthetic-invalid-secret"',
      name: 'mcp_invoke',
      id: 'invalid-json',
    );
    yield AttemptCompleted('toolUse', 'call');
  }
}

class _SteeredClient implements ModelClient, StreamingMode {
  final started = Completer<void>();
  final seen = <String>[];

  @override
  String get adapter => 'fixture';

  @override
  bool get streaming => true;

  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    if (!started.isCompleted) {
      started.complete();
      await cancel.signal;
      return;
    }
    final text =
        history.singleWhere((row) => row['origin'] == 'steer')['text']
            as String;
    seen.add(text);
    yield TextDelta(text.substring(0, 15));
    yield TextDelta(text.substring(15));
    yield AttemptCompleted(
      'endTurn',
      'answer',
      continuation: {'privateProviderState': text},
    );
  }
}
