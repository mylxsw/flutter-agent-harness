import 'dart:io';

import 'package:flutter_agent_harness/hooks.dart';
import 'package:flutter_agent_harness/policy_host.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/sandbox.dart';
import 'package:flutter_agent_harness/workspace.dart';
import 'package:test/test.dart';

void main() {
  late Directory root, workspace;
  setUp(() {
    root = Directory.systemTemp.createTempSync('hooks-test-');
    workspace = Directory('${root.path}/work')..createSync();
    File('${workspace.path}/source.txt').writeAsStringSync('original');
  });
  tearDown(() => root.deleteSync(recursive: true));

  Future<MemoryLog> run(
    SessionHooks hooks, {
    String permissionMode = 'bypassPermissions',
    String name = 'write_file',
    Json arguments = const {'path': 'source.txt', 'content': 'updated'},
    Future<ApprovalDecision> Function(Json)? approval,
  }) async {
    final log = MemoryLog();
    final policy = createPolicy(
      PolicyOptions(
        permissionMode: permissionMode,
        sandbox: SandboxVerification.detect(
          SandboxPolicy(workspace.path, enabled: false),
        ),
      ),
      Workspace(workspace),
      null,
      root,
      [],
      log.append,
    );
    await Run(
      log: log,
      policy: policy,
      tools: policy.tools,
      hooks: hooks,
      nonInteractive: true,
      decideWithReason: approval,
      model: (history, _) async => history.last['role'] == 'user'
          ? Reply.call(name, arguments)
          : Reply.answer('done'),
    ).execute('perform the tool call');
    return log;
  }

  test(
    'runs the lifecycle and authorizes the replacement before execution',
    () async {
      final order = <String>[];
      final log = await run(
        SessionHooks(
          beforeTurn: (event, _) {
            order.add(event['type'] as String);
            return const HookDecision.allow();
          },
          beforeToolCall: (event, _) async {
            order.add(event['type'] as String);
            expect(event['arguments']['path'], 'source.txt');
            expect(
              () => event['arguments']['path'] = 'bypass.txt',
              throwsUnsupportedError,
            );
            return const HookDecision.modify({
              'path': 'target.txt',
              'content': 'updated',
            });
          },
          afterToolCall: (event, _) {
            order.add(event['type'] as String);
            expect(event['arguments']['path'], 'target.txt');
            expect(event['result']['status'], 'ok');
          },
          onTurnFinished: (event, _) => order.add(event['status'] as String),
          onTaskStateChanged: (event, _) =>
              order.add('state:${event['status']}'),
        ),
        permissionMode: 'default',
        approval: (event) async {
          order.add('approval');
          expect(event['resource']['path'], 'target.txt');
          return const ApprovalDecision('once');
        },
      );
      expect(order, [
        'beforeTurn',
        'state:running',
        'beforeToolCall',
        'approval',
        'afterToolCall',
        'completed',
        'state:completed',
      ]);
      expect(log.events.last['status'], 'completed');
      expect(
        File('${workspace.path}/source.txt').readAsStringSync(),
        'original',
      );
      expect(
        File('${workspace.path}/target.txt').readAsStringSync(),
        'updated',
      );
    },
  );

  test(
    'late cancellation cannot replace a published terminal outcome',
    () async {
      final cancellation = Cancellation();
      final log = MemoryLog();
      final observed = <String>[];
      final status = await Run(
        cancellation: cancellation,
        hooks: SessionHooks(
          onTurnFinished: (event, _) => observed.add(event['status'] as String),
          onTaskStateChanged: (event, token) {
            observed.add(event['status'] as String);
            if (event['status'] == 'completed') token.cancel();
          },
        ),
        log: log,
        model: (_, _) async => Reply.answer('done'),
      ).execute('complete the turn');
      expect(cancellation.cancelled, isTrue);
      expect(status, 'completed');
      expect(observed, ['running', 'completed', 'completed']);
      expect(log.events.last, containsPair('status', 'completed'));
      expect(log.events.last, containsPair('answer', 'done'));
    },
  );

  test('a denying beforeTurn skips the model and tools', () async {
    final log = await run(
      SessionHooks(beforeTurn: (_, _) => const HookDecision.deny('reason')),
    );
    expect(log.events.map((e) => e['type']), isNot(contains('modelRequested')));
    expect(log.events.last, containsPair('reason', 'hookDenied'));
  });

  for (final (arguments, reason) in <(Json, String)>[
    ({'path': 'source.txt'}, 'invalidHookArguments'),
    ({'path': '../escape', 'content': 'escape'}, 'hookPolicyRejected'),
  ]) {
    test('rejects modified arguments with $reason', () async {
      final log = await run(
        SessionHooks(beforeToolCall: (_, _) => HookDecision.modify(arguments)),
      );
      expect(log.events.last, containsPair('reason', reason));
      expect(log.events.map((e) => e['type']), isNot(contains('toolStarted')));
    });
  }

  test('a hook can omit the version observed by an earlier read', () async {
    final log = MemoryLog();
    final policy = createPolicy(
      PolicyOptions(permissionMode: 'bypassPermissions'),
      Workspace(workspace),
      null,
      root,
      [],
      log.append,
    );
    final result = await Run(
      log: log,
      policy: policy,
      tools: policy.tools,
      hooks: SessionHooks(
        beforeToolCall: (event, _) => event['name'] == 'edit_file'
            ? const HookDecision.modify({
                'path': 'source.txt',
                'oldText': 'original',
                'newText': 'rewritten',
              })
            : const HookDecision.allow(),
      ),
      model: (history, _) async {
        final last = history.last;
        if (last['role'] == 'user')
          return Reply.call('read_file', {'path': 'source.txt'});
        if (last['name'] == 'read_file') {
          return Reply.call('edit_file', {
            'path': 'source.txt',
            'oldText': 'original',
            'newText': 'model edit',
            'expectedVersion': last['result']['version'],
          });
        }
        expect(last['result']['hookModifiedArguments']['newText'], 'rewritten');
        return Reply.answer('done');
      },
    ).execute('edit the source');
    expect(result, 'completed');
    expect(
      File('${workspace.path}/source.txt').readAsStringSync(),
      'rewritten',
    );
  });

  test('a hook cannot enable network or background execution', () async {
    final log = await run(
      SessionHooks(
        beforeToolCall: (_, _) =>
            const HookDecision.modify({'command': 'echo ok', 'network': true}),
      ),
      name: 'run_shell',
      arguments: {'command': 'echo ok'},
    );
    expect(log.events.last, containsPair('reason', 'hookPolicyElevation'));
    expect(log.events.map((e) => e['type']), isNot(contains('toolStarted')));
  });

  test(
    'pre-hook exceptions fail closed and post observers can fail independently',
    () async {
      final denied = await run(
        SessionHooks(
          beforeToolCall: (_, _) =>
              throw StateError('sentinel-hook-private-error'),
        ),
      );
      expect(denied.events.last, containsPair('reason', 'hookDenied'));
      expect(
        denied.events.toString(),
        isNot(contains('sentinel-hook-private-error')),
      );
      final allowed = await run(
        SessionHooks(
          afterToolCall: (_, _) =>
              throw StateError('sentinel-hook-private-error'),
        ),
        arguments: {'path': 'new.txt', 'content': 'updated'},
      );
      expect(allowed.events.last, containsPair('status', 'completed'));
      expect(
        allowed.events.where((e) => e['type'] == 'hookFailed').single['hook'],
        'afterToolCall',
      );
    },
  );
}
