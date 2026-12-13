import 'dart:async';
import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleStore;

class _Agent extends ExternalAgentAdapter {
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
    return const ExternalObservation(
      TaskState.succeeded,
      data: {'answer': 'ok'},
    );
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
