import 'dart:async';
import 'dart:io';
import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleStore;

class _Agent extends ExternalAgentAdapter {
  final data = <String, dynamic>{'answer': 'ok'};
  int calls = 0, polls = 0, lookups = 0, cancels = 0;
  @override
  ExternalAgentCapabilities get capabilities =>
      const ExternalAgentCapabilities(ExternalAgentMode.poll);
  @override
  Future<ExternalReceipt> dispatch(ExternalDispatch request) async {
    calls++;
    return ExternalReceipt(request.key);
  }

  @override
  Future<ExternalReceipt?> recover(String key) async {
    lookups++;
    return ExternalReceipt(key);
  }

  @override
  Future<ExternalObservation> poll(ExternalReceipt receipt) async {
    polls++;
    return ExternalObservation(TaskState.succeeded, data: data);
  }

  @override
  Future<void> cancel(String key, ExternalReceipt? receipt) async {
    cancels++;
  }
}

void main() {
  late ExampleStore db;
  late _Agent agent;
  const target = 'mcp:fixture';
  setUp(() {
    db = ExampleStore();
    agent = _Agent();
  });
  Future<TaskWatcher> open() =>
      TaskWatcher.open(db, namespace: 'external', adapters: {target: agent});
  Future<String> launch(TaskWatcher watcher) => watcher.dispatchAsync(
    target: target,
    parent: 'parent',
    idempotencyKey: 'one',
    prompt: 'check',
    workspace: 'tenant',
  );
  TaskScope owner(TreeBudget budget, [String workspace = 'tenant']) =>
      TaskScope(
        sessionId: 'session',
        runId: 'c' * 32,
        budget: budget,
        environment: TaskEnvironment(
          workspace: workspace,
          model: () => throw StateError('no model'),
          permissionMode: 'default',
          tools: {},
          resumeContext: {},
        ),
      );
  TaskRequest request(String key) => TaskRequest({
    'target': target,
    'title': 'check',
    'prompt': 'check',
    'workspaceMode': 'remote',
  }, defaultKey: key);

  for (final stored in [false, true]) {
    test(
      'committed replay survives another failed registration stored=$stored',
      () async {
        final watcher = await open()
          ..start();
        final directory = stored
            ? null
            : Directory.systemTemp.createTempSync('replay-tasks-');
        if (directory != null)
          addTearDown(() => directory.deleteSync(recursive: true));
        final engine = stored
            ? await HarnessEngine.stored(
                ExampleStore(),
                namespace: 'jobs',
                externalWatches: watcher,
              )
            : HarnessEngine(taskDirectory: directory, externalWatches: watcher);
        final jobs = engine.orchestrator!;
        final scope = owner(TreeBudget());
        final delivered = watcher.wakeups.first;
        final a = await jobs.dispatchAsync(scope, request('completed'));
        await jobs.applyExternalWakeAsync(await delivered);
        final committed = jobs.statusFor('session', a.id);
        expect(committed['state'], 'succeeded');
        final failure = StateError('registration');
        db.beforeCommit = (_) async => throw failure;
        final failed = throwsA(
          isA<HostFailure>().having((e) => e.cause, 'cause', same(failure)),
        );
        addTearDown(() async {
          await engine.close();
          await expectLater(watcher.close(), failed);
        });
        await expectLater(
          jobs.dispatchAsync(scope, request('uncertain')),
          failed,
        );
        final replay = await jobs.dispatchAsync(scope, request('completed'));
        expect(replay.toJson(), committed);
        for (final key in ['uncertain', 'new']) {
          await expectLater(jobs.dispatchAsync(scope, request(key)), failed);
        }
        expect(agent.calls, 1);
        expect(jobs.listSession('session'), hasLength(2));
      },
    );
  }

  test(
    'failed registration blocks same and new keys until reconciliation',
    () async {
      final watcher = await open()
        ..start();
      final ledger = ExampleStore();
      Future<HarnessEngine> engine(TaskWatcher watches) => HarnessEngine.stored(
        ledger,
        namespace: 'ledger',
        externalWatches: watches,
      );
      final runtime = await engine(watcher);
      final jobs = runtime.orchestrator!;
      final scope = owner(TreeBudget(maxConcurrency: 1));
      final failure = StateError('registration');
      db.beforeCommit = (_) async => throw failure;
      final failed = throwsA(
        isA<HostFailure>().having((e) => e.cause, 'cause', same(failure)),
      );
      for (final key in ['one', 'one', 'two']) {
        await expectLater(jobs.dispatchAsync(scope, request(key)), failed);
      }
      expect(jobs.listSession('session'), hasLength(1));
      expect(agent.calls, 0);
      expect(db.data, isEmpty);
      await runtime.close();
      await expectLater(watcher.close(), failed);
      db.beforeCommit = null;
      final reopened = await open()
        ..start();
      final recovered = await engine(reopened);
      final result = await recovered.orchestrator!.dispatchAsync(
        owner(TreeBudget()),
        request('one'),
      );
      expect(result.state, TaskState.failed);
      expect(agent.calls, 0);
      await recovered.close();
      await reopened.close();
    },
  );

  for (final stored in [true, false]) {
    test(
      'task projection detaches the wake at append stored=$stored',
      () async {
        final watcher = await open()
          ..start();
        final ledger = ExampleStore();
        final directory = stored
            ? null
            : Directory.systemTemp.createTempSync('wake-projection-');
        if (directory != null)
          addTearDown(() => directory.deleteSync(recursive: true));
        Future<HarnessEngine> engine() async => stored
            ? await HarnessEngine.stored(
                ledger,
                namespace: 'events',
                externalWatches: watcher,
              )
            : HarnessEngine(taskDirectory: directory, externalWatches: watcher);
        final harness = await engine();
        final jobs = harness.orchestrator!;
        final delivered = watcher.wakeups.first;
        final task = await jobs.dispatchAsync(
          owner(TreeBudget()),
          request('one'),
        );
        final source = await delivered;
        final nested = ['pending'];
        final data = <String, dynamic>{
          'answer': 'stable',
          'deep': {'value': nested},
        };
        final entered = Completer<void>(), release = Completer<void>();
        ledger.beforeCommit = (batch) async {
          if (batch.rows.last['state'] == 'succeeded') {
            entered.complete();
            await release.future;
          }
        };
        final applying = jobs.applyExternalWakeAsync((
          id: source.id,
          taskId: source.taskId,
          parent: source.parent,
          reason: source.reason,
          observation: ExternalObservation(TaskState.succeeded, data: data),
        ));
        if (stored) {
          await entered.future;
          nested[0] = 'changed during commit';
          data['answer'] = 'edited';
          release.complete();
        }
        await applying;
        final original = jobs.statusFor('session', task.id);
        nested[0] = 'changed after commit';
        data['answer'] = 'later';
        final current = jobs.statusFor('session', task.id);
        await harness.close();
        final check = await engine();
        final replay = check.orchestrator!.statusFor('session', task.id);
        await check.close();
        await watcher.close();
        expect(original, replay);
        expect(current, replay);
        expect(replay['external']['data']['deep']['value'], ['pending']);
      },
    );
  }
  for (final stage in ['receipt', 'terminal', 'success']) {
    test('wait and concurrent cancel honor watch commit $stage', () async {
      final watcher = await open()
        ..start();
      final engine = await HarnessEngine.stored(
        ExampleStore(),
        namespace: 'tasks',
        externalWatches: watcher,
      );
      final runtime = engine.orchestrator!;
      final entered = Completer<void>(), release = Completer<void>();
      final failure = StateError('not committed');
      final failed = throwsA(
        isA<HostFailure>().having((e) => e.cause, 'cause', same(failure)),
      );
      db.beforeCommit = (batch) async {
        final row = batch.rows.last['record'];
        if (row['receipt'] == null ||
            stage != 'receipt' && row['pollCount'] == 0)
          return;
        entered.complete();
        await release.future;
        if (stage != 'success') throw failure;
      };
      final task = await runtime.dispatchAsync(
        owner(TreeBudget()),
        request('job'),
      );
      final spec = {
        'taskIds': [task.id],
      };
      final waiting = expectLater(
        runtime
            .wait('session', spec, Cancellation())
            .timeout(const Duration(seconds: 3)),
        stage == 'success' ? completes : failed,
      );
      await entered.future.timeout(const Duration(seconds: 3));
      var returned = false;
      Future<void>? cancel;
      if (stage != 'receipt') {
        cancel = expectLater(
          runtime
              .cancel('session', task.id)
              .whenComplete(() => returned = true),
          stage == 'success'
              ? completion(containsPair('state', 'succeeded'))
              : failed,
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(returned, isFalse);
        expect(runtime.hasLiveTasks('session'), isTrue);
        expect(watcher.pendingWakeups, isEmpty);
      }
      release.complete();
      await waiting;
      await cancel;
      expect(agent.cancels, 0);
      if (stage != 'success') {
        expect(runtime.hasLiveTasks('session'), isTrue);
        await expectLater(
          runtime.wait('session', spec, Cancellation()),
          failed,
        );
      } else {
        expect(runtime.hasLiveTasks('session'), isFalse);
      }
      await engine.close();
      await expectLater(
        watcher.close(),
        stage == 'success' ? completes : failed,
      );
      expect(db.owners, isEmpty);
    });
  }

  test('observation is detached before commit and matches replay', () async {
    final watcher = await open()
      ..start();
    final entered = Completer<void>(), release = Completer<void>();
    db.beforeCommit = (batch) async {
      if (batch.rows.last['record']['pollCount'] != 1) return;
      entered.complete();
      await release.future;
    };
    final nested = ['original'];
    agent.data['nested'] = nested;
    final delivered = watcher.wakeups.first;
    final id = await launch(watcher);
    await entered.future;
    nested[0] = 'edited';
    agent.data['answer'] = 'changed';
    release.complete();
    final event = await delivered;
    expect(event.observation.data, {
      'answer': 'ok',
      'nested': ['original'],
    });
    expect(watcher.status(id)!['observation'], event.observation.toJson());
    await watcher.close();
    final again = await open();
    expect(
      again.pendingWakeups.single.observation.toJson(),
      event.observation.toJson(),
    );
    await again.close();
  });

  test(
    'rejected async admission releases its slot and permits another job',
    () async {
      final watcher = await open()
        ..start();
      final engine = await HarnessEngine.stored(
        ExampleStore(),
        namespace: 'tasks',
        externalWatches: watcher,
      );
      final runtime = engine.orchestrator!;
      final budget = TreeBudget(maxConcurrency: 1);
      await expectLater(
        runtime.dispatchAsync(owner(budget, ''), request('bad')),
        throwsArgumentError,
      );
      expect(runtime.listSession('session').single['state'], 'failed');
      expect(runtime.hasLiveTasks('session'), isFalse);
      expect(agent.calls, 0);
      final wake = watcher.wakeups.first;
      final valid = await runtime.dispatchAsync(owner(budget), request('good'));
      await runtime.applyExternalWakeAsync(await wake);
      expect(runtime.statusFor('session', valid.id)['state'], 'succeeded');
      expect(agent.calls, 1);
      await engine.close();
      await watcher.close();
    },
  );

  test(
    'external task, durable wake, restart before and after acknowledgement',
    () async {
      final store = ExampleStore();
      var watcher = await open()
        ..start();
      await expectLater(open(), throwsA(isA<SessionBusy>()));
      Future<HarnessEngine> engine() => HarnessEngine.stored(
        store,
        namespace: 'tasks',
        externalWatches: watcher,
      );
      var runtime = await engine();
      final scope = TaskScope(
        sessionId: 'session',
        runId: newId(),
        budget: TreeBudget(),
        environment: TaskEnvironment(
          workspace: 'tenant',
          model: () => throw StateError('no model'),
          permissionMode: 'default',
          tools: {},
          resumeContext: {},
        ),
      );
      final wake = watcher.wakeups.first;
      final task = await runtime.orchestrator!.dispatchAsync(
        scope,
        TaskRequest({
          'target': target,
          'title': 'check',
          'prompt': 'check',
          'workspaceMode': 'remote',
        }, defaultKey: 'one'),
      );
      final spec = {
        'taskIds': [task.id],
      };
      final delivered = await wake.timeout(const Duration(seconds: 4));
      expect(runtime.orchestrator!.readyToResume('session', spec), isFalse);
      expect(
        await runtime.orchestrator!.applyExternalWakeAsync(delivered),
        'session',
      );
      expect(runtime.orchestrator!.readyExternalWakeIds('session', spec), [
        delivered.id,
      ]);
      await runtime.close();
      await watcher.close();
      watcher = await open()
        ..start();
      runtime = await engine();
      final replay = watcher.pendingWakeups.single;
      expect(replay.id, delivered.id);
      expect(
        await runtime.orchestrator!.applyExternalWakeAsync(replay),
        'session',
      );
      expect(runtime.orchestrator!.readyToResume('session', spec), isTrue);
      expect(
        runtime.orchestrator!.statusFor('session', task.id)['answer'],
        'ok',
      );
      await watcher.acknowledgeAsync(replay.id);
      await runtime.close();
      await watcher.close();
      watcher = await open()
        ..start();
      expect(watcher.pendingWakeups, isEmpty);
      expect(watcher.hasPendingWork, isFalse);
      expect(db.reads, 3);
      expect(agent.calls, 1);
      expect(agent.polls, 1);
      await watcher.close();
      expect(db.owners, isEmpty);
    },
  );
  for (final stage in ['intent', 'receipt', 'wake', 'ack', 'cancel']) {
    test('nothing visible or dispatched before $stage commit', () async {
      final watcher = await open()
        ..start();
      final entered = Completer<void>(), release = Completer<void>();
      final id = TaskWatcher.taskId('parent', 'one');
      db.beforeCommit = (batch) async {
        final row = batch.rows.last['record'];
        final phase = row['cancelPending'] == true
            ? 'cancel'
            : row['receipt'] == null
            ? 'intent'
            : row['pollCount'] == 0
            ? 'receipt'
            : row['wakes'].isEmpty
            ? 'ack'
            : 'wake';
        if (phase == stage && !entered.isCompleted) {
          entered.complete();
          await release.future;
        }
      };
      final events = <TaskWake>[];
      watcher.wakeups.listen(events.add);
      final wake = watcher.wakeups.first;
      final starting = launch(watcher);
      final cancelling = stage == 'cancel' ? watcher.cancel(id) : null;
      final ack = stage == 'ack'
          ? watcher.acknowledgeAsync((await wake).id)
          : null;
      await entered.future.timeout(const Duration(seconds: 3));
      switch (stage) {
        case 'intent':
          expect(agent.calls, 0);
          expect(watcher.status(id), isNull);
          expect(watcher.activeTaskIds, isEmpty);
        case 'receipt':
          expect(agent.polls, 0);
          expect(watcher.status(id)?['receipt'], isNull);
        case 'cancel':
          expect(agent.cancels, 0);
          expect(agent.calls, 0);
        case 'wake':
          expect(watcher.pendingWakeups, isEmpty);
          expect(events, isEmpty);
          expect(watcher.status(id)?['observation']['state'], 'dispatching');
        case 'ack':
          expect(watcher.pendingWakeups, hasLength(1));
      }
      release.complete();
      await starting;
      await cancelling;
      final result = await wake;
      await ack;
      if (stage == 'cancel') {
        expect(result.observation.state, TaskState.cancelled);
        expect(agent.calls, 0);
        expect(agent.cancels, 1);
      } else {
        expect(result.observation.state, TaskState.succeeded);
        expect(agent.calls, 1);
      }
      await watcher.close();
    });
  }
  test('lost receipt commit reopens by key without another dispatch', () async {
    final watcher = await open()
      ..start();
    final error = Completer<Object>();
    watcher.wakeups.listen(
      (_) => fail('uncommitted'),
      onError: (Object e) => error.complete(e),
    );
    db.beforeCommit = (batch) async {
      if (batch.rows.any((e) => e['record']['receipt'] != null))
        throw StateError('unavailable');
    };
    await launch(watcher);
    expect(await error.future, isA<HostFailure>());
    expect(agent.polls, 0);
    await expectLater(watcher.close(), throwsA(isA<HostFailure>()));
    expect(db.owners, isEmpty);
    db.beforeCommit = null;
    final reopened = await open();
    final wake = reopened.wakeups.first;
    reopened.start();
    expect((await wake).observation.state, TaskState.succeeded);
    expect(agent.calls, 1);
    expect(agent.lookups, 1);
    await reopened.close();
  });
}
