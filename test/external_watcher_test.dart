@TestOn('mac-os || linux')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/adapters/http.dart';
import 'package:flutter_agent_harness/external_agent.dart';
import 'package:flutter_agent_harness/engine.dart';
import 'package:flutter_agent_harness/runtime.dart'
    show ToolFailure, HostFailure;
import '../example/portable.dart' show ExampleStore;
import 'package:flutter_agent_harness/watcher.dart';
import 'package:test/test.dart';

class _Adapter extends ExternalAgentAdapter {
  final ExternalAgentMode mode;
  _Adapter([this.mode = ExternalAgentMode.poll]);
  final changesController = StreamController<void>.broadcast();
  ExternalObservation result = const ExternalObservation(TaskState.running);
  Completer<ExternalObservation>? heldPoll;
  Completer<ExternalReceipt>? heldDispatch;
  bool loseReply = false, contendOnce = false;
  int dispatches = 0, reads = 0, cancels = 0, recoveries = 0;

  @override
  ExternalAgentCapabilities get capabilities => ExternalAgentCapabilities(mode);

  @override
  Future<ExternalReceipt> dispatch(ExternalDispatch request) async {
    dispatches++;
    if (contendOnce && dispatches == 1) throw const ExternalDispatchContended();
    if (loseReply) throw const HttpException('response lost');
    return heldDispatch?.future ?? ExternalReceipt(request.key);
  }

  @override
  Future<ExternalReceipt?> recover(String key) async {
    recoveries++;
    return ExternalReceipt(key);
  }

  @override
  Future<ExternalObservation> poll(ExternalReceipt receipt) async {
    reads++;
    return heldPoll?.future ?? result;
  }

  @override
  Future<void> cancel(String key, ExternalReceipt? receipt) async => cancels++;

  @override
  Stream<void> changes(ExternalReceipt receipt) => changesController.stream;
}

Future<void> until(bool Function() check) async {
  final stop = Stopwatch()..start();
  while (!check()) {
    if (stop.elapsed > const Duration(seconds: 6)) fail('Condition timed out');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  late Directory root;
  late TaskWatcher watcher;

  setUp(
    () => root = Directory.systemTemp.createTempSync('external-watch-test'),
  );
  tearDown(() async {
    await watcher.close();
    root.deleteSync(recursive: true);
  });

  WatchOptions options({DateTime? deadline, Duration? stall}) => WatchOptions(
    interval: const Duration(milliseconds: 15),
    maxInterval: const Duration(milliseconds: 40),
    deadline: deadline,
    stallAfter: stall,
  );
  String dispatch({WatchOptions? settings, String prompt = 'check fixture'}) =>
      watcher.dispatch(
        target: 'fixture',
        parent: 'parent',
        idempotencyKey: 'key',
        prompt: prompt,
        workspace: root.path,
        options: settings ?? options(),
      );

  for (final failCommit in [true, false])
    test('wake publication remains consistent, failure=$failCommit', () async {
      const target = 'mcp:fixture';
      watcher = TaskWatcher(root, {target: _Adapter()})..start();
      final db = ExampleStore();
      final runtime = await Orchestrator.open(
        db,
        namespace: 'wakes',
        approvals: ApprovalCoordinator(),
        externalWatches: watcher,
      );
      final owner = TaskScope(
        sessionId: 'owner',
        runId: 'a' * 32,
        budget: TreeBudget(),
        environment: TaskEnvironment(
          workspace: 'fixture',
          model: () => throw StateError('external'),
          permissionMode: 'default',
          tools: {},
          resumeContext: {},
        ),
      );
      final task = await runtime.dispatchAsync(
        owner,
        TaskRequest({
          'target': target,
          'title': 'test',
          'prompt': 'test',
          'workspaceMode': 'remote',
        }, defaultKey: 'job'),
      );
      final spec = {
        'taskIds': [task.id],
      };
      final entered = Completer<void>(), release = Completer<void>();
      final error = StateError('wake failed');
      final failed = throwsA(
        isA<HostFailure>().having((e) => e.cause, 'cause', same(error)),
      );
      db.beforeCommit = (batch) async {
        if (batch.rows.any((e) => e['state'] == 'succeeded')) {
          entered.complete();
          await release.future;
          if (failCommit) throw error;
        }
      };
      final waiting = expectLater(
        runtime
            .wait(owner.sessionId, spec, Cancellation())
            .timeout(const Duration(seconds: 4)),
        failCommit ? failed : completes,
      );
      final id = task.externalWatchId!;
      final applying = expectLater(
        runtime.applyExternalWakeAsync((
          id: '$id/1',
          taskId: id,
          parent: task.id,
          reason: TaskWakeReason.terminal,
          observation: const ExternalObservation(TaskState.succeeded),
        )),
        failCommit ? failed : completes,
      );
      await entered.future;
      expect(runtime.readyToResume(owner.sessionId, spec), isFalse);
      expect(runtime.statusFor(owner.sessionId, task.id)['state'], 'running');
      expect(runtime.hasLiveTasks(owner.sessionId), isTrue);
      release.complete();
      await Future.wait([waiting, applying]);
      expect(runtime.hasLiveTasks(owner.sessionId), failCommit);
      expect(runtime.readyToResume(owner.sessionId, spec), !failCommit);
      expect(
        runtime.statusFor(owner.sessionId, task.id)['state'],
        failCommit ? 'running' : 'succeeded',
      );
      await expectLater(runtime.close(), failCommit ? failed : completes);
      expect(db.owners, isEmpty);
    });
  test(
    'restored external jobs share the root concurrency limit with new jobs',
    () async {
      final agent = _Adapter();
      final directory = Directory('${root.path}/ledger');
      const target = 'mcp:fixture';
      Orchestrator open() {
        watcher = TaskWatcher(Directory('${root.path}/watch'), {target: agent})
          ..start();
        return Orchestrator(
          directory,
          approvals: ApprovalCoordinator(),
          externalWatches: watcher,
        );
      }

      var runtime = open();
      addTearDown(() => runtime.close());
      final owner = 'owner';
      final run = 'a' * 32, otherRun = 'b' * 32;
      TaskScope scope(String id) => TaskScope(
        sessionId: owner,
        runId: id,
        budget: runtime.budget(id, null),
        environment: TaskEnvironment(
          workspace: root.path,
          model: () => throw StateError('Local fixture'),
          permissionMode: 'default',
          tools: {},
          resumeContext: {},
        ),
      );
      TaskRecord submit(TaskScope scope, String key, {bool local = false}) =>
          runtime.dispatch(
            scope,
            TaskRequest({
              'target': local ? 'subagent:reviewer' : target,
              'title': key,
              'prompt': key,
              'workspaceMode': local ? 'inherit_readonly' : 'remote',
              'watch': {'pollIntervalMs': 25},
            }, defaultKey: key),
          );
      final denied = throwsA(
        isA<ToolFailure>().having(
          (e) => e.toString(),
          'reason',
          'taskConcurrencyLimit',
        ),
      );
      final initial = scope(run);
      final jobs = [for (var i = 0; i < 4; i++) submit(initial, 'restored-$i')];
      await until(
        () => jobs.every(
          (job) =>
              (watcher.status(job.externalWatchId!)!['pollCount'] as int) > 0,
        ),
      );
      await runtime.close();
      watcher.close();

      runtime = open();
      final restored = scope(run), other = scope(otherRun);
      expect(
        jobs.map((job) => runtime.tasks.lookup(job.id)!.state),
        everyElement(TaskState.running),
      );
      expect(() => submit(restored, 'local', local: true), denied);
      expect(() => submit(restored, 'external'), denied);
      for (var i = 0; i < 4; i++) {
        expect(submit(other, 'other-$i').state, TaskState.running);
      }
      expect(() => submit(other, 'other overflow', local: true), denied);

      Future<TaskWake> release(TaskRecord job) async {
        await watcher.cancel(job.externalWatchId!);
        final wake = watcher.pendingWakeups.singleWhere(
          (wake) => wake.parent == job.id,
        );
        runtime.applyExternalWake(wake);
        watcher.acknowledge(wake.id);
        return wake;
      }

      final duplicate = await release(jobs.first);
      expect(runtime.tasks.lookup(jobs.first.id)!.state, TaskState.cancelled);
      final local = submit(restored, 'local', local: true);
      expect(local.state, TaskState.queued);
      runtime.applyExternalWake(duplicate);
      expect(() => submit(restored, 'external'), denied);
      expect(() => submit(other, 'other overflow'), denied);
      await until(() => runtime.tasks.lookup(local.id)!.state.terminal);

      await release(jobs[1]);
      expect(submit(restored, 'replacement').state, TaskState.running);
      expect(
        submit(restored, 'local replacement', local: true).state,
        TaskState.queued,
      );
      expect(() => submit(restored, 'restored overflow'), denied);
      expect(() => submit(other, 'other overflow'), denied);
    },
  );

  test(
    'HTTP wakes and unregisters on the first terminal poll after ten running reads',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var gets = 0, puts = 0, messages = 0, deletes = 0;
      final finish = Completer<void>();
      final paths = <String>{};
      server.listen((request) async {
        paths.add(request.uri.pathSegments.take(2).join('/'));
        final reply = request.response;
        switch (request.method) {
          case 'PUT':
            puts++;
            final body =
                jsonDecode(await utf8.decoder.bind(request).join()) as Json;
            expect(body, {'prompt': 'check fixture'});
            reply.statusCode = HttpStatus.accepted;
          case 'GET':
            gets++;
            if (gets > 10) await finish.future;
            reply.write(
              jsonEncode({'state': gets > 10 ? 'succeeded' : 'running'}),
            );
          case 'POST':
            messages++;
            expect(jsonDecode(await utf8.decoder.bind(request).join()), {
              'message': 'note',
            });
          case 'DELETE':
            deletes++;
        }
        await reply.close();
      });
      watcher = TaskWatcher(root, {
        'fixture': HttpAgentAdapter(
          endpoint: Uri.parse('http://127.0.0.1:${server.port}/jobs'),
          messages: true,
        ),
      });
      final terminal = watcher.wakeups.firstWhere(
        (wake) => wake.reason == TaskWakeReason.terminal,
      );
      watcher.start();
      final id = dispatch();
      expect(dispatch(), id);
      expect(() => dispatch(prompt: 'other'), throwsStateError);
      await until(() => watcher.status(id)!['pollCount'] == 10);
      expect(watcher.status(id)!['pollCount'], 10);
      expect(puts, 1);
      expect(watcher.pendingWakeups, isEmpty);
      await watcher.sendMessage(id, 'note');
      expect(messages, 1);
      final elapsed = Stopwatch()..start();
      finish.complete();
      final resumed = await terminal.timeout(const Duration(seconds: 2));
      expect(resumed.parent, 'parent');
      expect(resumed.observation.state, TaskState.succeeded);
      expect(gets, 11);
      expect(deletes, 0);
      expect(paths.length, 1);
      expect(watcher.activeTaskIds, isEmpty);
      expect(watcher.status(id)!['watch']['active'], false);
      expect(watcher.pendingWakeups.single.id, resumed.id);
      watcher.acknowledge(resumed.id);
      expect(watcher.pendingWakeups, isEmpty);
      print(
        'HTTP fixture: polls before terminal=10, '
        'terminal poll=$gets, watch wake=${elapsed.elapsedMilliseconds}ms, '
        'active memory=0 disk=false, dispatches=$puts',
      );
    },
  );

  for (final stored in [false, true])
    test(
      'HTTP intervention clearance updates parent status without a wake, stored=$stored',
      () async {
        var state = 'waiting_input';
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((request) async {
          await request.drain<void>();
          if (request.method == 'POST') state = 'running';
          if (request.method == 'GET') {
            request.response.write(jsonEncode({'state': state}));
          }
          await request.response.close();
        });
        final adapters = {
          'mcp:fixture': HttpAgentAdapter(
            endpoint: Uri.parse('http://127.0.0.1:${server.port}/jobs'),
            messages: true,
          ),
        };
        watcher = stored
            ? await TaskWatcher.open(
                ExampleStore(),
                namespace: 'watch',
                adapters: adapters,
              )
            : TaskWatcher(Directory('${root.path}/watch'), adapters);
        final engine = stored
            ? await HarnessEngine.stored(
                ExampleStore(),
                namespace: 'engine',
                externalWatches: watcher,
              )
            : HarnessEngine(
                taskDirectory: Directory('${root.path}/engine'),
                externalWatches: watcher,
              );
        addTearDown(engine.close);
        final orchestrator = engine.orchestrator!;
        final reasons = <TaskWakeReason>[];
        final sub = watcher.wakeups.listen((wake) async {
          reasons.add(wake.reason);
          await orchestrator.applyExternalWakeAsync(wake);
          await watcher.acknowledgeAsync(wake.id);
        });
        addTearDown(sub.cancel);
        watcher.start();
        final task = await orchestrator.dispatchAsync(
          TaskScope(
            sessionId: 'owner',
            runId: 'parent',
            budget: TreeBudget(),
            environment: TaskEnvironment(
              workspace: root.path,
              model: () => throw StateError('Unexpected model call'),
              permissionMode: 'default',
              tools: {},
              resumeContext: {},
            ),
          ),
          TaskRequest({
            'target': 'mcp:fixture',
            'title': 'fixture',
            'prompt': 'fixture',
            'workspaceMode': 'remote',
            'watch': {'pollIntervalMs': 25},
          }, defaultKey: 'key'),
        );
        final watchId = task.toJson()['externalWatchId'] as String;
        final wait = {
          'taskIds': [task.id],
        };
        await until(
          () =>
              orchestrator.statusFor('owner', task.id)['state'] ==
              'waiting_input',
        );
        expect(orchestrator.readyToResume('owner', wait), true);
        await orchestrator.messageExternal('owner', task.id, {
          'text': 'continue',
        });
        await until(
          () => watcher.status(watchId)!['observation']['state'] == 'running',
        );
        expect(orchestrator.readyToResume('owner', wait), false);
        await until(
          () => orchestrator.statusFor('owner', task.id)['state'] == 'running',
        );
        expect(
          (await orchestrator.refreshExternal('owner', task.id))['state'],
          'running',
        );
        final spec = {
          ...wait,
          'afterSequence': {task.id: 0},
        };
        var done = false;
        final waiting = orchestrator
            .wait('owner', spec, Cancellation())
            .then((_) => done = true);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(done, isFalse);
        expect(orchestrator.tasks.lookup(task.id)!.state, TaskState.running);
        expect(orchestrator.readyToResume('owner', wait), false);
        expect(reasons, [TaskWakeReason.intervention]);
        state = 'succeeded';
        await until(() => orchestrator.readyToResume('owner', wait));
        await waiting;
        expect(reasons, [TaskWakeReason.intervention, TaskWakeReason.terminal]);
      },
    );

  test(
    'timeout unregisters immediately while the only poll is still pending',
    () async {
      final adapter = _Adapter()..heldPoll = Completer();
      watcher = TaskWatcher(root, {'fixture': adapter});
      final terminal = watcher.wakeups.first;
      watcher.start();
      final id = dispatch(
        settings: options(
          deadline: DateTime.now().add(const Duration(milliseconds: 1200)),
        ),
      );
      await until(() => adapter.reads == 1);
      expect(
        (await terminal.timeout(const Duration(seconds: 3))).observation.state,
        TaskState.timedOut,
      );
      expect(adapter.cancels, 1);
      expect(watcher.activeTaskIds, isEmpty);
      expect(watcher.status(id)!['watch']['active'], false);
      expect(adapter.heldPoll!.isCompleted, false);
      adapter.heldPoll!.complete(
        const ExternalObservation(TaskState.succeeded),
      );
      await Future<void>.delayed(const Duration(milliseconds: 55));
      expect(adapter.reads, 1);
      expect(
        watcher.pendingWakeups.single.observation.state,
        TaskState.timedOut,
      );
      print(
        'Timeout: state=timed_out, active memory=0 disk=false, polls=${adapter.reads}',
      );
    },
  );

  test(
    'cancellation immediately unregisters even before a receipt arrives',
    () async {
      final adapter = _Adapter()..heldDispatch = Completer();
      watcher = TaskWatcher(root, {'fixture': adapter})..start();
      final id = dispatch();
      final cancelled = watcher.cancel(id);
      expect(watcher.activeTaskIds, isEmpty);
      expect(watcher.status(id)!['watch']['active'], false);
      await cancelled;
      adapter.heldDispatch!.complete(ExternalReceipt(id));
      await Future<void>.delayed(const Duration(milliseconds: 45));
      expect(adapter.reads, 0);
      expect(adapter.cancels, 1);
      expect(
        watcher.pendingWakeups.single.observation.state,
        TaskState.cancelled,
      );
      print(
        'Cancel: state=cancelled, active memory=0 disk=false, polls=${adapter.reads}',
      );
    },
  );

  for (final timeout in [false, true]) {
    test(
      'HTTP cancellation drains after a 503 with its status watch stopped ($timeout)',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        var cancels = 0;
        final second = Completer<void>();
        server.listen((request) async {
          await request.drain<void>();
          final response = request.response;
          if (request.method == 'DELETE') {
            cancels++;
            if (cancels == 1) {
              response.statusCode = HttpStatus.serviceUnavailable;
            } else {
              await second.future;
              response.statusCode = HttpStatus.noContent;
            }
          } else if (request.method == 'GET') {
            response.write('{"state":"running"}');
          }
          await response.close();
        });
        watcher = TaskWatcher(root, {
          'fixture': HttpAgentAdapter(
            endpoint: Uri.parse('http://127.0.0.1:${server.port}/jobs'),
          ),
        })..start();
        final id = dispatch(
          settings: options(
            deadline: timeout
                ? DateTime.now().add(const Duration(milliseconds: 300))
                : null,
          ),
        );
        try {
          if (!timeout) await watcher.cancel(id);
          await until(() => cancels == 1);
          expect(watcher.activeTaskIds, isEmpty);
          expect(watcher.status(id)!['watch']['active'], false);
          expect(watcher.status(id)!['cancelPending'], true);
          final pollCount = watcher.status(id)!['pollCount'];
          await until(() => cancels == 2);
          second.complete();
          await until(() => watcher.status(id)!['cancelPending'] == false);
          expect(watcher.status(id)!['pollCount'], pollCount);
        } finally {
          if (!second.isCompleted) second.complete();
        }
      },
    );
  }

  test(
    'receipt recovery never resubmits and durable terminal wake can be replayed',
    () async {
      final agent = _Adapter()..loseReply = true;
      watcher = TaskWatcher(root, {'fixture': agent})..start();
      final id = dispatch();
      await until(() => agent.recoveries == 1 && agent.reads > 0);
      watcher.close();
      agent.result = const ExternalObservation(TaskState.succeeded);
      watcher = TaskWatcher(root, {'fixture': agent});
      final terminal = watcher.wakeups.first;
      watcher.start();
      expect((await terminal).taskId, id);
      watcher.close();
      watcher = TaskWatcher(root, {'fixture': agent})..start();
      expect(
        watcher.pendingWakeups.single.observation.state,
        TaskState.succeeded,
      );
      expect(agent.dispatches, 1);
      expect(agent.recoveries, 1);
      expect(watcher.activeTaskIds, isEmpty);
    },
  );

  test(
    'crash during a contention retry reconciles the receipt without another dispatch',
    () async {
      final agent = _Adapter()
        ..contendOnce = true
        ..heldDispatch = Completer();
      watcher = TaskWatcher(root, {'fixture': agent})..start();
      final id = dispatch();
      await until(() => agent.dispatches == 2);
      final disk =
          jsonDecode(File('${root.path}/$id.json').readAsStringSync()) as Json;
      expect(disk.containsKey('retryDispatch'), false);
      watcher.close();
      watcher = TaskWatcher(root, {'fixture': agent})..start();
      await until(() => agent.recoveries == 1 && agent.reads >= 1);
      agent.heldDispatch!.complete(ExternalReceipt(id));
      expect(agent.dispatches, 2);
      expect(watcher.status(id)!['receipt'], id);
    },
  );

  test(
    'restart expires the deadline without another poll or dispatch',
    () async {
      final agent = _Adapter();
      watcher = TaskWatcher(root, {'fixture': agent})..start();
      final id = dispatch(
        settings: options(
          deadline: DateTime.now().add(const Duration(milliseconds: 1100)),
        ),
      );
      await until(() => agent.reads == 1);
      watcher.close();
      await Future<void>.delayed(const Duration(milliseconds: 1150));
      watcher = TaskWatcher(root, {'fixture': agent})..start();
      expect(watcher.status(id)!['watch']['active'], false);
      expect(
        watcher.pendingWakeups.single.observation.state,
        TaskState.timedOut,
      );
      expect(agent.reads, 1);
      expect(agent.dispatches, 1);
    },
  );

  test(
    'push coalesces reads and wakes only for unique interventions and milestones',
    () async {
      final agent = _Adapter(ExternalAgentMode.push);
      addTearDown(agent.changesController.close);
      watcher = TaskWatcher(root, {'fixture': agent})..start();
      final id = dispatch();
      await until(() => agent.reads == 1);
      final held = agent.heldPoll = Completer();
      agent.changesController.add(null);
      await until(() => agent.reads == 2);
      for (var i = 0; i < 20; i++) {
        agent.changesController.add(null);
      }
      await Future<void>.delayed(const Duration(milliseconds: 24));
      expect(agent.reads, 2);
      agent.heldPoll = null;
      agent.result = const ExternalObservation(
        TaskState.waitingApproval,
        progress: '1',
        intervention: 'review',
        milestone: 'checkpoint',
      );
      held.complete(agent.result);
      await until(() => agent.reads == 3);
      agent.result = const ExternalObservation(
        TaskState.waitingApproval,
        progress: '2',
        intervention: 'review',
      );
      agent.changesController.add(null);
      await until(() => agent.reads == 4);
      agent.result = const ExternalObservation(
        TaskState.waitingApproval,
        progress: '3',
        intervention: 'review',
        milestone: 'checkpoint',
      );
      agent.changesController.add(null);
      await until(() => watcher.status(id)!['pollCount'] == 5);
      expect(watcher.pendingWakeups.map((wake) => wake.reason), [
        TaskWakeReason.intervention,
        TaskWakeReason.milestone,
      ]);
      expect(agent.reads, 5);
    },
  );

  test(
    'a stalled push task wakes only once while progress is unchanged',
    () async {
      final agent = _Adapter(ExternalAgentMode.push)..heldPoll = Completer();
      addTearDown(agent.changesController.close);
      watcher = TaskWatcher(root, {'fixture': agent});
      final wake = watcher.wakeups.first;
      watcher.start();
      dispatch(settings: options(stall: const Duration(milliseconds: 300)));
      expect((await wake).reason, TaskWakeReason.stall);
      agent.heldPoll!.complete(
        const ExternalObservation(TaskState.dispatching),
      );
      await Future<void>.delayed(const Duration(milliseconds: 350));
      expect(watcher.pendingWakeups.single.reason, TaskWakeReason.stall);
    },
  );
}
