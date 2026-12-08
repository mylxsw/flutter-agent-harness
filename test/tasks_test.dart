import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/budget.dart';
import 'package:flutter_agent_harness/engine.dart';
import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/runtime.dart' show ToolFailure, newId;
import 'package:flutter_agent_harness/sandbox.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory root, store, workspace;
  late HarnessEngine engine;
  late Orchestrator runtime;
  late String session, run;

  setUp(() {
    root = Directory.systemTemp.createTempSync('task-runtime-');
    store = Directory(p.join(root.path, 'store'));
    workspace = Directory(p.join(root.path, 'workspace'))..createSync();
    engine = HarnessEngine(taskDirectory: store);
    runtime = engine.orchestrator!;
    session = newId();
    run = newId();
  });

  tearDown(() async {
    await engine.close();
    root.deleteSync(recursive: true);
  });

  TaskScope scope(
    ModelClient Function() model, {
    TreeBudget? budget,
    String tier = 'safe',
    Set<String> tools = const {
      'read_file',
      'write_file',
      'list_dir',
      'ask_user',
      ...taskToolNames,
    },
    bool externalApprovals = false,
    void Function(Json)? observe,
  }) => TaskScope(
    sessionId: session,
    runId: run,
    budget: budget ?? TreeBudget(),
    environment: TaskEnvironment(
      workspace: workspace.resolveSymbolicLinksSync(),
      model: model,
      tier: tier,
      sandbox: SandboxMode.workspaceWrite,
      tools: tools,
      event: observe,
      externalApprovals: externalApprovals,
      outputReserve: 32,
    ),
  );

  Future<Json> settled(TaskRecord task) async {
    await runtime
        .wait(session, {
          'taskIds': [task.id],
        }, Cancellation())
        .timeout(const Duration(seconds: 5));
    return runtime.statusFor(session, task.id);
  }

  test(
    'idempotency is scoped, routing failure is terminal, and the ledger repairs its index',
    () async {
      final owner = scope(
        () => throw StateError('Unavailable route must never build a model'),
      );
      final first = runtime.dispatch(
        owner,
        request('first', target: 'cli:codex'),
      );
      expect(
        runtime.dispatch(owner, request('first', target: 'cli:codex')).id,
        first.id,
      );
      expect(
        () => runtime.dispatch(owner, request('first', target: 'acp:claude')),
        throwsA(reason('taskIdempotencyConflict')),
      );
      expect(
        () => runtime.statusFor('other-session', first.id),
        throwsA(reason('unknownTask')),
      );
      final result = await settled(first);
      expect(result, containsPair('state', 'failed'));
      expect(result, containsPair('retryable', false));
      expect(result, containsPair('executor', 'cli:codex'));
      expect(result, containsPair('pollCount', 0));
      final log = File(p.join(store.path, 'tasks', first.id, 'events.jsonl'));
      final rows = log
          .readAsLinesSync()
          .map((line) => jsonDecode(line) as Json)
          .toList();
      expect(rows.map((row) => row['schemaVersion']), everyElement(1));
      expect(rows.map((row) => row['state']), [
        'queued',
        'dispatching',
        'failed',
      ]);
      expect(log.readAsStringSync(), isNot(contains('private prompt')));
      expect(
        () => runtime.tasks.transition(first.id, TaskState.running),
        throwsStateError,
      );
      expect(() => TaskStore(store), throwsA(isA<Exception>()));

      await engine.close();
      log.writeAsStringSync('{"truncated":', mode: FileMode.append);
      final index = File(p.join(store.path, 'tasks', 'index.json'))
        ..deleteSync();
      final reopened = Orchestrator(store, approvals: ApprovalCoordinator());
      try {
        expect(reopened.statusFor(session, first.id), result);
        expect(log.readAsLinesSync(), hasLength(3));
        expect(jsonDecode(index.readAsStringSync())['tasks'], [result]);
      } finally {
        await reopened.close();
      }
    },
  );

  test(
    'parent tier, tool intersection, input response and deadline are enforced',
    () async {
      final questionSeen = Completer<Json>();
      final model = _Model((history, schemas, cancel) async* {
        expect(schemas.keys, unorderedEquals(['ask_user', 'read_file']));
        if (history.last['role'] != 'tool') {
          yield call('ask_user', {
            'question': 'Choose one',
            'options': [
              {'id': 'a', 'label': 'First'},
            ],
          });
        } else {
          yield TextDelta(jsonEncode(history.last['result']));
          yield AttemptCompleted('endTurn', 'stop');
        }
      });
      final owner = scope(
        () => model,
        tools: const {'ask_user', 'read_file', 'write_file'},
        observe: (row) {
          if (row['type'] == 'questionAsked') questionSeen.complete(row);
        },
      );
      final child = runtime.dispatch(
        owner,
        request(
          'question',
          extra: {
            'tier': 'yolo',
            'outputSchema': {
              'type': 'object',
              'required': ['choiceIds'],
            },
          },
        ),
      );
      final visible = await questionSeen.future.timeout(
        const Duration(seconds: 5),
      );
      expect(visible['taskId'], child.id);
      expect((await settled(child))['state'], 'waiting_input');
      expect(runtime.status(owner, child.id), containsPair('tier', 'safe'));
      expect(
        () => runtime.message(session, child.id, {
          'questionId': 'wrong',
          'answer': {'choice': 'a'},
        }),
        throwsA(reason('taskInputUnavailable')),
      );
      runtime.message(session, child.id, {
        'questionId': visible['questionId'],
        'answer': {'choice': 'a'},
      });
      // Let the pending response resume before waiting for another signal.
      await Future<void>.delayed(Duration.zero);
      expect((await settled(child))['output'], {
        'status': 'answered',
        'choiceIds': ['a'],
      });

      final waiting = scope(
        () => _Model((_, _, cancel) async* {
          await cancel.signal;
        }),
      );
      final deadline = runtime.dispatch(
        waiting,
        request(
          'deadline',
          extra: {
            'watch': {
              'deadlineMs': 25,
              'stallAfterMs': 10,
              'pollIntervalMs': 2,
            },
          },
        ),
      );
      expect((await settled(deadline))['state'], 'timed_out');
    },
  );

  test(
    'tree admission is shared and cancellation releases capacity before returning',
    () async {
      final blocked = scope(
        () => _Model((_, _, cancel) async* {
          await cancel.signal;
        }),
        budget: TreeBudget(maxConcurrency: 1),
      );
      final first = runtime.dispatch(blocked, request('one'));
      expect(
        () => runtime.dispatch(blocked, request('two')),
        throwsA(reason('taskConcurrencyLimit')),
      );
      expect((await runtime.cancel(session, first.id))['state'], 'cancelled');
      final second = runtime.dispatch(blocked, request('two'));
      await Future<void>.delayed(Duration.zero);
      expect((await runtime.cancel(session, second.id))['state'], 'cancelled');
      expect(runtime.hasLiveTasks(session), isFalse);

      final tree = TreeBudget(maxDepth: 2);
      expect(() => tree.admit(3), throwsA(reason('taskDepthLimit')));
    },
  );

  test(
    'a real descendant cannot dispatch beyond the root depth limit',
    () async {
      final model = _Model((history, schemas, cancel) async* {
        final last = history.last;
        if (last['role'] == 'tool') {
          final result = last['result'] as Json;
          yield TextDelta(
            result['reason'] as String? ?? result['output'] as String,
          );
          yield AttemptCompleted('endTurn', 'stop');
          return;
        }
        final prompt = history.first['text'] as String;
        yield call('task_dispatch', {
          'target': 'subagent:reviewer',
          'title': 'nested $prompt',
          'prompt': 'descendant',
          'workspaceMode': 'inherit_readonly',
          'wait': true,
        });
      });
      final owner = scope(() => model);
      final first = runtime.dispatch(owner, request('root'));
      expect((await settled(first))['output'], 'taskDepthLimit');
      final records = runtime.list(owner);
      expect(records, hasLength(2));
      expect(records.last['parentTaskId'], first.id);
      expect(records.last['rootRunId'], run);
      expect(records.last['state'], 'succeeded');
    },
  );

  test(
    'shared token and USD reservations survive replay and reject competing spend',
    () async {
      final rootLedger = BudgetLedger(
        'turn',
        100,
        (_, _) {},
        const [],
        costLimit: 121,
        prices: const {'inputPerMillion': 1, 'outputPerMillion': 2},
      );
      final tree = runtime.budget(run, rootLedger);
      final childLedger = BudgetLedger(
        'child',
        null,
        (_, _) {},
        const [],
        shared: tree.ledger,
      );
      expect(rootLedger.reserve('root', 80, output: 20), isTrue);
      expect(childLedger.reserve('child', 15, output: 15), isFalse);
      expect(childLedger.shortfall, 'costBudget');
      expect(childLedger.reserve('child', 21), isFalse);
      expect(childLedger.shortfall, 'tokenBudget');
      rootLedger.settle('root', 80, output: 20);
      expect(childLedger.reserve('child', 20), isTrue);
      childLedger.settle('child', 20);
      expect(
        () => runtime.dispatch(
          scope(() => throw StateError('unexpected'), budget: tree),
          request('over'),
        ),
        throwsA(reason('tokenBudget')),
      );
      runtime.releaseBudget(run);
      final replay = runtime.budget(run, rootLedger);
      expect(replay.ledger!.settled, 100);
      expect(replay.ledger!.spent, 120);
    },
  );
}

Matcher reason(String code) =>
    isA<ToolFailure>().having((e) => e.reason, 'reason', code);

TaskRequest request(
  String key, {
  String target = 'subagent:reviewer',
  Json extra = const {},
}) => TaskRequest({
  'target': target,
  'title': key,
  'prompt': 'private prompt',
  'workspaceMode': 'inherit_readonly',
  ...extra,
}, defaultKey: key);

typedef _Script =
    Stream<ModelDelta> Function(List<Json>, Map<String, Json>, Cancellation);

class _Model implements ModelClient {
  _Model(this.script);
  final _Script script;
  @override
  String get adapter => 'task-test';

  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) => script(history, schemas, cancel).expand(
    (event) => event is CallFragment
        ? [event, AttemptCompleted('toolUse', 'tool_calls')]
        : [event],
  );
}

CallFragment call(String name, Json args) =>
    CallFragment(0, jsonEncode(args), name: name, id: newId());
