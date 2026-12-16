import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/budget.dart';
import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';

import '../example/portable.dart' show ExampleStore;

void main() {
  late Orchestrator runtime;
  late Directory workspace;
  late ExampleStore store;
  late String owner;

  Future<Orchestrator> open() => Orchestrator.open(
    store,
    namespace: 'durable-subagents',
    approvals: ApprovalCoordinator(),
  );

  setUp(() async {
    workspace = Directory.systemTemp.createTempSync('subagent-scope-');
    store = ExampleStore();
    owner = newId();
    runtime = await open();
  });

  tearDown(() async {
    await runtime.close();
    workspace.deleteSync(recursive: true);
  });

  TaskScope scope(
    _Model model, {
    List<String> roleTools = const [],
    String? workingDirectory,
    String? revision,
    BudgetLedger? ledger,
    String permissionMode = 'default',
  }) => TaskScope(
    sessionId: owner,
    runId: newId(),
    budget: TreeBudget(ledger: ledger),
    environment: TaskEnvironment(
      workspace: workingDirectory ?? workspace.path,
      model: () => model,
      permissionMode: permissionMode,
      tools: {'read_file', ...taskToolNames},
      redact: (text) => text.replaceAll('fixture-private-value', '[redacted]'),
      roles: [
        TaskRole(
          name: 'audit',
          model: 'fixture',
          modelRevision: revision,
          instructions: 'Summarize findings.',
          tools: roleTools,
          outputReserve: 32,
          createClient: (_, _, _) => model,
        ),
      ],
    ),
  );

  Future<Json> finish(TaskRecord task) async {
    await runtime.wait(task.owner, {
      'taskIds': [task.id],
    }, Cancellation());
    return runtime.statusFor(task.owner, task.id);
  }

  test(
    'hosted journal carries four bounded redacted replies across a reopen',
    () async {
      final histories = <List<Json>>[];
      final model = _Model((history, tools, _) async* {
        histories.add(history);
        final text = history.last['text'] as String;
        yield TextDelta(
          'reply $text fixture-private-value\nx-api-key: synthetic-marker\n'
          '${'x' * 1100}beyond-limit',
        );
        yield AttemptCompleted('endTurn', 'stop');
      });
      final anchor = await runtime.dispatchAsync(
        scope(model),
        request('seed', open: true),
      );
      await finish(anchor);
      final id = anchor.id;
      for (var index = 1; index <= 5; index++) {
        await finish(
          await runtime.dispatchAsync(
            scope(model),
            request('turn-$index', id: id),
          ),
        );
      }
      await runtime.close();
      runtime = await open();
      final next = await runtime.dispatchAsync(
        scope(model),
        request('next', id: id),
      );
      expect(await finish(next), containsPair('subagentSessionTurn', 7));
      final history = histories.last;
      expect(history.last['text'], 'next');
      final prior = history.first['text'] as String;
      expect(prior, contains('reply turn-2'));
      expect(prior, contains('reply turn-5'));
      for (final excluded in [
        'seed',
        'turn-1',
        'fixture-private-value',
        'synthetic-marker',
        'beyond-limit',
      ]) {
        expect(prior, isNot(contains(excluded)));
      }
      expect(prior, contains('[redacted]'));
      expect(await runtime.closeSubagentSession(scope(model), id), {
        'subagentSessionId': id,
        'closed': true,
      });
      expect(
        (await runtime.dispatchAsync(scope(model), request('next', id: id))).id,
        next.id,
      );
      await runtime.close();
      runtime = await open();
      await expectLater(
        runtime.dispatchAsync(scope(model), request('closed', id: id)),
        throwsA(reason('subagentSessionClosed')),
      );
      expect(histories, hasLength(7));
    },
  );

  test(
    'busy, retry, binding changes and budget constraints precede execution',
    () async {
      final entered = Completer<void>();
      var requests = 0;
      final model = _Model((history, tools, cancellation) async* {
        requests++;
        if (history.last['text'] == 'blocked') {
          entered.complete();
          await cancellation.signal;
          return;
        }
        yield TextDelta('done');
        yield AttemptCompleted('endTurn', 'stop');
      });
      final anchor = await runtime.dispatchAsync(
        scope(model),
        request('blocked', open: true),
      );
      await entered.future;
      expect(
        (await runtime.dispatchAsync(
          scope(model),
          request('blocked', open: true),
        )).id,
        anchor.id,
      );
      await expectLater(
        runtime.dispatchAsync(scope(model), request('new', id: anchor.id)),
        throwsA(reason('subagentSessionBusy')),
      );
      await expectLater(
        runtime.closeSubagentSession(scope(model), anchor.id),
        throwsA(reason('subagentSessionBusy')),
      );
      expect((await runtime.cancel(owner, anchor.id))['state'], 'cancelled');

      final other = workspace.createTempSync('other-');
      for (final changed in [
        scope(model, roleTools: ['read_file']),
        scope(model, workingDirectory: other.path),
        scope(model, revision: 'rotated'),
        scope(model, permissionMode: 'bypassPermissions'),
      ]) {
        await expectLater(
          runtime.dispatchAsync(changed, request('new', id: anchor.id)),
          throwsA(reason('subagentSessionBindingChanged')),
        );
      }
      final capped = scope(
        model,
        ledger: BudgetLedger('tree', 1, (_, _) {}, const []),
      );
      final denied = await runtime.dispatchAsync(
        capped,
        request('new', id: anchor.id),
      );
      expect(
        await finish(denied),
        allOf(
          containsPair('state', 'failed'),
          containsPair('reason', 'tokenBudget'),
        ),
      );
      expect(requests, 1);
      final valid = await runtime.dispatchAsync(
        scope(model),
        request('valid', id: anchor.id),
      );
      expect(await finish(valid), containsPair('output', 'done'));
      expect(requests, 2);
    },
  );

  test('only the opening parent task can address its nested session', () async {
    final model = _Model((history, tools, _) async* {
      final prompt = history.where((row) => row['role'] == 'user').last['text'];
      if (prompt == 'child') {
        yield TextDelta('child reply');
        yield AttemptCompleted('endTurn', 'stop');
        return;
      }
      if (history.last['role'] == 'tool') {
        yield TextDelta(jsonEncode(history.last['result']));
        yield AttemptCompleted('endTurn', 'stop');
        return;
      }
      final action = jsonDecode(prompt as String) as Json;
      yield CallFragment(
        0,
        jsonEncode(action['args']),
        name: action['name'],
        id: newId(),
      );
      yield AttemptCompleted('toolUse', 'tool_calls');
    });

    Future<Json> parent(String name, Json args) async {
      final task = await runtime.dispatchAsync(
        scope(model),
        TaskRequest({
          'target': 'subagent:reviewer',
          'title': 'Parent',
          'prompt': jsonEncode({'name': name, 'args': args}),
          'workspaceMode': 'inherit_readonly',
        }, defaultKey: newId()),
      );
      final result = await finish(task);
      return jsonDecode(result['output']) as Json;
    }

    final nested = await parent('task_dispatch', {
      ...args('child'),
      'openSession': true,
      'wait': true,
    });
    final id = nested['subagentSessionId'] as String;
    expect(nested['output'], 'child reply');
    expect(
      runtime.list(scope(model)).map((row) => row['taskId']),
      isNot(contains(id)),
    );
    expect(
      () => runtime.status(scope(model), id),
      throwsA(reason('unknownTask')),
    );
    await expectLater(
      runtime.dispatchAsync(scope(model), request('outside', id: id)),
      throwsA(reason('unknownSubagentSession')),
    );
    final sibling = await parent('task_dispatch', {
      ...args('child'),
      'subagentSessionId': id,
    });
    expect(sibling, containsPair('reason', 'unknownSubagentSession'));
    final close = await parent('task_cancel', {'subagentSessionId': id});
    expect(close, containsPair('reason', 'unknownSubagentSession'));
  });
}

Json args(String text) => {
  'target': 'subagent:audit',
  'title': 'Audit',
  'prompt': text,
  'workspaceMode': 'inherit_readonly',
};

TaskRequest request(String text, {bool open = false, String? id}) =>
    TaskRequest({
      ...args(text),
      if (open) 'openSession': true,
      if (id != null) 'subagentSessionId': id,
    }, defaultKey: text);

Matcher reason(String value) =>
    isA<ToolFailure>().having((e) => e.reason, 'reason', value);

final class _Model implements ModelClient {
  _Model(this.reply);

  final Stream<ModelDelta> Function(List<Json>, Map<String, Json>, Cancellation)
  reply;

  @override
  String get adapter => 'fixture';

  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> tools,
    Cancellation cancellation,
  ) => reply(history, tools, cancellation);
}
