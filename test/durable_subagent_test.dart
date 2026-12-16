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
    String? sessionId,
    bool reviewer = true,
    bool alternate = false,
    bool defaultRedaction = false,
    int? maxTurns,
    BudgetLedger? ledger,
    String permissionMode = 'default',
  }) {
    final environment = TaskEnvironment(
      workspace: workingDirectory ?? workspace.path,
      model: () => model,
      permissionMode: permissionMode,
      maxTurns: maxTurns,
      tools: {'read_file', ...taskToolNames},
      roles: [
        if (alternate)
          TaskRole(
            name: 'alternate',
            model: 'fixture',
            instructions: 'Produce alternative work.',
            tools: [],
            outputReserve: 32,
            createClient: (_, _, _) => model,
          ),
        if (reviewer)
          TaskRole(
            name: 'verify',
            model: 'fixture',
            instructions: 'Verify the facts independently.',
            tools: ['read_file', 'task_dispatch'],
            outputReserve: 32,
            createClient: (_, _, _) => model,
          ),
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
    );
    return TaskScope(
      sessionId: sessionId ?? owner,
      runId: newId(),
      budget: TreeBudget(ledger: ledger),
      environment: defaultRedaction
          ? environment
          : environment.protectEvidence(
              (text) => text.replaceAll('fixture-private-value', '[redacted]'),
            ),
    );
  }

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

  test(
    'controlled claims are atomic and reviews are bound and isolated',
    () async {
      final working = Completer<void>();
      final release = Completer<void>();
      final reviewing = Completer<void>();
      final reviewed = Completer<void>();
      var executions = 0;
      var reviews = 0;
      final model = _Model((history, tools, _) async* {
        final prompt = history.single['text'] as String;
        if (prompt.startsWith('Review the supplied deliverable')) {
          reviews++;
          expect(tools, isEmpty);
          expect(jsonDecode(prompt.split('\n').last), {
            'title': 'Audit',
            'deliverable': 'finished [redacted]',
          });
          reviewing.complete();
          await reviewed.future;
          yield TextDelta(
            '{"decision":"approve","reason":"checked fixture-private-value"}',
          );
        } else {
          executions++;
          working.complete();
          await release.future;
          yield TextDelta('finished fixture-private-value');
        }
        yield AttemptCompleted('endTurn', 'stop');
      });
      addTearDown(() {
        if (!release.isCompleted) release.complete();
        if (!reviewed.isCompleted) reviewed.complete();
      });

      final parent = scope(model, alternate: true);
      final claim = work('publish', 'claim', prompt: 'work');
      final futures = [
        runtime.dispatchAsync(parent, claim),
        runtime.dispatchAsync(parent, claim),
        runtime.dispatchAsync(parent, claim),
      ];
      final competition = expectLater(
        runtime.dispatchAsync(
          parent,
          work(
            'publish',
            'claim',
            prompt: 'work',
            target: 'subagent:alternate',
          ),
        ),
        throwsA(reason('taskIdempotencyConflict')),
      );
      final admissions = await Future.wait(futures);
      await competition;
      final task = admissions.first;
      expect(admissions.map((task) => task.id).toSet(), {task.id});
      await working.future;
      final active = runtime.tasks.lookup(task.id)!;
      expect(
        () => runtime.tasks.update(task.id, {'workItem': null}),
        throwsStateError,
      );
      expect(
        () => runtime.tasks.update(task.id, {'sessionId': newId()}),
        throwsStateError,
      );
      expect(
        () => runtime.tasks.update(task.id, {
          'workItemReview': {'decision': 'approve', 'reason': 'premature'},
        }),
        throwsStateError,
      );
      expect(runtime.tasks.lookup(task.id)!.sequence, active.sequence);
      expect(executions, 1);
      release.complete();
      final result = await finish(task);
      final review = work('publish', 'review', receipt: result);
      expect(runtime.workItems(parent)['accepted'], isEmpty);
      for (final target in [
        'subagent:audit',
        'subagent:alternate',
        'subagent:verify',
      ]) {
        expect(
          () => runtime.tasks.enqueue(
            work('publish', 'review', receipt: result, target: target),
            owner: owner,
            runId: parent.runId,
            rootRunId: parent.runId,
            workspace: workspace.path,
            redact: (value) => value,
            deadlineAt: null,
          ),
          throwsStateError,
        );
      }

      Future<void> deny(TaskScope scope, TaskRequest request, String code) =>
          expectLater(
            runtime.dispatchAsync(scope, request),
            throwsA(reason(code)),
          );
      await deny(scope(model, sessionId: newId()), review, 'unknownWorkItem');
      await deny(scope(model, reviewer: false), review, 'taskRoleChanged');
      await deny(
        scope(model, permissionMode: 'plan'),
        review,
        'taskReadOnlyParent',
      );
      await deny(
        parent,
        work('publish', 'review', receipt: result, target: 'subagent:audit'),
        'workItemSelfReview',
      );
      await deny(
        parent,
        work(
          'publish',
          'review',
          receipt: {...result, 'sequence': (result['sequence'] as int) - 1},
        ),
        'staleWorkItemVersion',
      );
      expect(
        () => work('publish', 'review', receipt: result, forged: true),
        throwsA(reason('invalidWorkItem')),
      );
      expect(reviews, 0);
      await deny(
        parent,
        work(
          'publish',
          'review',
          receipt: result,
          target: 'subagent:alternate',
        ),
        'workItemReviewerMismatch',
      );
      final reviewTask = await runtime.dispatchAsync(parent, review);
      await reviewing.future;
      final runningReview = runtime.tasks.lookup(reviewTask.id)!;
      expect(
        () => runtime.tasks.transition(reviewTask.id, TaskState.succeeded, {
          'workItemReview': {'decision': 'approve', 'reason': 'premature'},
        }),
        throwsStateError,
      );
      expect(
        runtime.tasks.lookup(reviewTask.id)!.sequence,
        runningReview.sequence,
      );
      expect(
        () => runtime.message(owner, reviewTask.id, {'text': 'approve'}),
        throwsA(reason('workItemReviewCannotBeSteered')),
      );
      expect(runtime.workItems(parent)['accepted'], isEmpty);
      reviewed.complete();
      final verdict = await finish(reviewTask);
      expect(verdict['workItemReview'], {
        'decision': 'approve',
        'reason': 'checked [redacted]',
      });
      final summary = runtime.workItems(parent);
      expect(summary['accepted'], [
        {
          'id': 'publish',
          'taskId': task.id,
          'sequence': result['sequence'],
          'reviewTaskId': reviewTask.id,
          'output': 'finished [redacted]',
        },
      ]);
      final receipt = (summary['workItems'] as List).single['receipts'].last;
      expect(
        () => receipt['review']['decision'] = 'return',
        throwsUnsupportedError,
      );
      await runtime.close();
      runtime = await open();
      expect(runtime.workItems(parent), summary);
      expect((await runtime.dispatchAsync(parent, review)).id, reviewTask.id);
      await deny(scope(model, reviewer: false), review, 'taskRoleChanged');
      expect(reviews, 1);
    },
  );

  test(
    'the default environment protects titles before persistence and review',
    () async {
      const placeholder = 'synthetic-title-placeholder';
      const title = 'Check Authorization: Bearer $placeholder';
      final model = _Model((history, _, _) async* {
        final prompt = history.last['text'] as String;
        if (prompt.startsWith('Review the supplied deliverable')) {
          expect(jsonDecode(prompt.split('\n').last), {
            'title': '[redacted]',
            'deliverable': 'verified result',
          });
          yield TextDelta('{"decision":"approve","reason":"checked"}');
        } else {
          yield TextDelta('verified result');
        }
        yield AttemptCompleted('endTurn', 'stop');
      });
      final parent = scope(model, defaultRedaction: true);
      final dispatch = work('protected', 'claim', prompt: 'work', title: title);
      final admission = await runtime.dispatchAsync(parent, dispatch);
      expect(admission.title, '[redacted]');
      final result = await finish(admission);
      final ordinary = await finish(
        await runtime.dispatchAsync(parent, request('normal title')),
      );
      expect(ordinary['taskTitle'], 'Audit');

      await runtime.close();
      for (final journal in store.data.values) {
        expect(jsonEncode(journal.rows), isNot(contains(placeholder)));
      }
      runtime = await open();
      final view = runtime.workItems(parent);
      expect(
        (view['workItems'] as List).single,
        containsPair('title', '[redacted]'),
      );
      expect(jsonEncode(view), isNot(contains(placeholder)));
      expect((await runtime.dispatchAsync(parent, dispatch)).id, admission.id);
      final review = await finish(
        await runtime.dispatchAsync(
          parent,
          work('protected', 'review', receipt: result),
        ),
      );
      expect(review['workItemReview'], containsPair('decision', 'approve'));
      expect(runtime.workItems(parent)['accepted'], hasLength(1));
    },
  );

  test(
    'controlled rework terminates after two returns and failures stay out of the summary',
    () async {
      final blocking = Completer<void>();
      final model = _Model((history, tools, cancellation) async* {
        final prompt = history.last['text'] as String;
        if (prompt == 'hold') {
          blocking.complete();
          await cancellation.signal;
          return;
        }
        if (prompt == 'fail') throw const ModelError('fixture failure');
        if (prompt == 'invalid review') {
          yield TextDelta('invalid');
        } else if (prompt.startsWith('Review the supplied deliverable')) {
          final evidence = jsonDecode(prompt.split('\n').last) as Json;
          yield TextDelta(
            evidence['deliverable'] == 'invalid'
                ? '{"decision":"approve","reason":"ok","taskId":"forged"}'
                : '{"decision":"return","reason":"needs correction"}',
          );
        } else {
          yield TextDelta('needs work');
        }
        yield AttemptCompleted('endTurn', 'stop');
      });
      final parent = scope(model, maxTurns: 1);
      Future<Json> dispatch(TaskRequest request) async =>
          finish(await runtime.dispatchAsync(parent, request));
      final first = await dispatch(work('beta', 'claim', prompt: 'first'));
      final initial = await dispatch(work('beta', 'review', receipt: first));
      final returned = runtime.workItems(parent);
      expect(
        (returned['workItems'] as List).single,
        containsPair('nextAction', 'rework'),
      );
      expect(returned['accepted'], isEmpty);
      final reviewId = initial['taskId'] as String;
      const forgedVerdict = {'decision': 'approve', 'reason': 'edited verdict'};
      expect(
        () => runtime.tasks.update(reviewId, {'workItemReview': forgedVerdict}),
        throwsStateError,
      );
      expect(
        () =>
            runtime.tasks.update(first['taskId'], {'output': 'edited result'}),
        throwsStateError,
      );
      expect(runtime.workItems(parent), returned);

      await runtime.close();
      const key = (collection: 'tasks', id: 'durable-subagents');
      final clean = store.data[key]!;
      final terminal = clean.rows.lastWhere(
        (row) =>
            row['task']?['taskId'] == reviewId && row['state'] == 'succeeded',
      );
      final edited = {
        ...terminal,
        'sequence': (terminal['sequence'] as int) + 1,
        'task': {...terminal['task'] as Json, 'workItemReview': forgedVerdict},
      };
      final queued = clean.rows.indexWhere(
        (row) => row['task']?['taskId'] == reviewId && row['state'] == 'queued',
      );
      final linked = clean.rows[queued]['task'] as Json;
      final mutatedAdmission = {
        ...clean.rows[queued],
        'task': {
          ...linked,
          'workItem': {...linked['workItem'] as Json, 'sequence': 1},
        },
      };
      List<Json> forgedReview({
        String? target,
        String? binding,
        int? version,
      }) => [
        for (final row in clean.rows)
          if (row['task'] case final Json task when task['taskId'] == reviewId)
            {
              ...row,
              'task': {
                ...task,
                if (target != null) 'target': target,
                if (target != null && task.containsKey('executor'))
                  'executor': target,
                if (binding != null) 'roleBinding': binding,
                if (version != null)
                  'workItem': {
                    ...task['workItem'] as Json,
                    'sequence': version,
                  },
                if (row['state'] == 'succeeded')
                  'workItemReview': forgedVerdict,
              },
            }
          else
            row,
      ];
      for (final rows in [
        [...clean.rows, edited],
        [...clean.rows]..[queued] = mutatedAdmission,
        forgedReview(target: 'subagent:audit'),
        forgedReview(target: 'subagent:alternate'),
        forgedReview(binding: first['roleBinding'] as String),
        forgedReview(version: 1),
      ]) {
        store.data[key] = JournalData(rows, blobs: clean.blobs);
        await expectLater(open(), throwsFormatException);
      }
      store.data[key] = clean;
      runtime = await open();
      expect(runtime.workItems(parent), returned);
      expect(
        runtime.statusFor(owner, reviewId)['workItemReview'],
        containsPair('decision', 'return'),
      );

      final revised = await dispatch(
        work('beta', 'rework', receipt: initial, prompt: 'revise'),
      );
      await expectLater(
        runtime.dispatchAsync(parent, work('beta', 'review', receipt: first)),
        throwsA(reason('staleWorkItemVersion')),
      );
      final second = await dispatch(work('beta', 'review', receipt: revised));
      await expectLater(
        runtime.dispatchAsync(
          parent,
          work('beta', 'rework', receipt: second, prompt: 'try again'),
        ),
        throwsA(reason('workItemReworkExhausted')),
      );
      final empty = await dispatch(
        work('invalid', 'claim', prompt: 'invalid review'),
      );
      final invalid = await dispatch(work('invalid', 'review', receipt: empty));
      expect(invalid, containsPair('reason', 'invalidWorkItemReview'));
      final failed = await dispatch(work('failed', 'claim', prompt: 'fail'));
      expect(failed, containsPair('state', 'failed'));
      final pending = await runtime.dispatchAsync(
        parent,
        work('cancel', 'claim', prompt: 'hold'),
      );
      await blocking.future;
      expect(
        await runtime.cancel(owner, pending.id),
        containsPair('state', 'cancelled'),
      );
      final replay = await runtime.dispatchAsync(
        parent,
        work('cancel', 'claim', prompt: 'hold'),
      );
      expect(replay.id, pending.id);
      final summary = runtime.workItems(parent);
      expect(summary['accepted'], isEmpty);
      final states = {
        for (final item in summary['workItems']) item['id']: item,
      };
      expect(states['beta'], containsPair('reason', 'workItemReworkExhausted'));
      expect(states['beta'], isNot(contains('nextAction')));
      expect(states['failed'], containsPair('state', 'failed'));
      expect(
        states['invalid'],
        containsPair('reason', 'invalidWorkItemReview'),
      );
      expect(states['cancel'], containsPair('state', 'cancelled'));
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
    expect(
      await parent('task_list', {'workItems': true}),
      containsPair('reason', 'workItemRequiresParent'),
    );
    expect(
      await parent('task_dispatch', {
        ...args('child'),
        'workItem': {
          'id': 'nested',
          'action': 'claim',
          'reviewer': 'subagent:verify',
        },
      }),
      containsPair('reason', 'workItemRequiresParent'),
    );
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

TaskRequest work(
  String id,
  String action, {
  String? prompt,
  String title = 'Audit',
  String? target,
  Json? receipt,
  bool forged = false,
}) => TaskRequest({
  ...args(prompt ?? 'Review the work item.'),
  'title': title,
  'target':
      target ?? (action == 'review' ? 'subagent:verify' : 'subagent:audit'),
  'workItem': {
    'id': id,
    'action': action,
    if (action == 'claim') 'reviewer': 'subagent:verify',
    if (receipt != null) ...{
      'taskId': receipt['taskId'],
      'sequence': receipt['sequence'],
    },
    if (forged) 'decision': 'approve',
  },
}, defaultKey: newId());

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
