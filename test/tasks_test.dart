import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/budget.dart';
import 'package:flutter_agent_harness/engine.dart';
import 'package:flutter_agent_harness/durable.dart';
import 'package:flutter_agent_harness/policy_host.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:flutter_agent_harness/harness.dart'
    show
        Sessions,
        SessionRepository,
        BufferedEventLog,
        Continuations,
        JournalData;
import 'package:flutter_agent_harness/workspace.dart';
import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/runtime.dart'
    show PolicyGate, ToolFailure, HostFailure, newId;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleStore;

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
    String permissionMode = 'default',
    Set<String> tools = const {
      'read_file',
      'write_file',
      'list_dir',
      'ask_user',
      ...taskToolNames,
    },
    bool externalApprovals = false,
    int? maxTurns,
    PolicyGate? gate,
    void Function(Json)? observe,
  }) => TaskScope(
    sessionId: session,
    runId: run,
    budget: budget ?? TreeBudget(),
    environment: TaskEnvironment(
      workspace: workspace.resolveSymbolicLinksSync(),
      model: model,
      permissionMode: permissionMode,
      tools: tools,
      event: observe,
      policy: gate,
      externalApprovals: externalApprovals,
      maxTurns: maxTurns,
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

  test('setting a cap does not initialize a second task owner', () async {
    final lazy = HarnessEngine(taskDirectory: store);
    addTearDown(lazy.close);
    final sessions = SessionStore(store);
    final dir = sessions.create(workspace);
    final host = DurableSession(dir, store: sessions, engine: lazy);
    addTearDown(host.close);
    final receipt = await host.setBudget(newId(), 120, null, null);
    expect(host.transcript.events.last['sequence'], receipt['sequence']);
  });

  test(
    'immutable journal snapshots still account for every parent request',
    () async {
      final sessions = Sessions(ExampleStore());
      final repo = sessions.session(await sessions.create());
      final host = DurableSession.stored(_Snapshots(repo));
      addTearDown(host.close);
      await host.setBudget(newId(), 100, null, null);
      var attempts = 0;
      final result = await host.submit(
        newId(),
        'count',
        null,
        (_) async => true,
        client: _Counted(50, (_, _, _) async* {
          yield UsageReported({'inputTokens': 50, 'outputTokens': 10});
          if (++attempts == 1) {
            yield call('echo', {});
          } else {
            yield TextDelta('unexpected');
            yield AttemptCompleted('endTurn', 'stop');
          }
        }),
        outputReserve: 10,
        strictLimits: true,
        tools: {
          'echo': Tool((_) => {'ok': true}),
        },
      );
      expect(attempts, 1);
      expect(result.status, 'incomplete');
    },
  );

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
    'parent permissionMode, tool intersection, input response and deadline are enforced',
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
            'permissionMode': 'bypassPermissions',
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
      expect(
        runtime.status(owner, child.id),
        containsPair('permissionMode', 'default'),
      );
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

  test('task output enforces references, patterns, and formats', () async {
    const schema = {
      'type': 'object',
      'properties': {
        'email': {r'$ref': '#/definitions/contact'},
      },
      'required': ['email'],
      'definitions': {
        'contact': {
          'type': 'string',
          'pattern': r'@example\.com$',
          'format': 'email',
        },
      },
    };
    for (final (email, valid) in [
      ('reader@example.com', true),
      ('reader@invalid.com', false),
      ('@example.com', false),
    ]) {
      final owner = scope(
        () => _Model((_, _, _) async* {
          yield TextDelta(jsonEncode({'email': email}));
          yield AttemptCompleted('endTurn', 'stop');
        }),
      );
      final task = runtime.dispatch(
        owner,
        request(email, extra: {'outputSchema': schema}),
      );
      final result = await settled(task);
      if (valid) {
        expect(result['output'], {'email': email});
      } else {
        expect(result, containsPair('state', 'failed'));
        expect(result, containsPair('reason', 'invalidTaskOutput'));
        expect(result['output'], isNull);
      }
    }
  });

  test(
    'task output enforces both bounds and formats within branches',
    () async {
      for (final (schema, output, valid) in [
        (
          {
            'properties': {
              'value': {'minimum': 10, 'exclusiveMinimum': 0},
            },
          },
          5,
          false,
        ),
        (
          {
            r'$schema': 'https://json-schema.org/draft/2020-12/schema',
            'properties': {
              'value': {
                'anyOf': [
                  {'type': 'string', 'format': 'email'},
                  {'type': 'null'},
                ],
              },
            },
          },
          'invalid',
          false,
        ),
        (
          {
            'properties': {
              'value': {'multipleOf': 0.1},
            },
          },
          0.3,
          true,
        ),
      ]) {
        final owner = scope(
          () => _Model((_, _, _) async* {
            yield TextDelta(jsonEncode({'value': output}));
            yield AttemptCompleted('endTurn', 'stop');
          }),
        );
        final task = runtime.dispatch(
          owner,
          request('value $output', extra: {'outputSchema': schema}),
        );
        final result = await settled(task);
        if (valid) {
          expect(result['output'], {'value': output});
        } else {
          expect(result, containsPair('reason', 'invalidTaskOutput'));
          expect(result['output'], isNull);
        }
      }
    },
  );

  test(
    'task output rejects rounded decimal and integral tokens before redaction',
    () async {
      for (final (value, constraint) in [
        ('0.30000000000000001', {'multipleOf': 0.1}),
        ('1000000000000000100.0', {'const': 1000000000000000128}),
      ]) {
        final owner = scope(
          () => _Model((_, _, _) async* {
            yield TextDelta('{"value":$value}');
            yield AttemptCompleted('endTurn', 'stop');
          }),
        );
        final task = runtime.dispatch(
          owner,
          request(
            'precise value $value',
            extra: {
              'outputSchema': {
                'properties': {'value': constraint},
              },
            },
          ),
        );
        expect(
          await settled(task),
          containsPair('reason', 'invalidTaskOutput'),
        );
      }
    },
  );

  for (final expected in [
    TaskState.timedOut,
    TaskState.cancelled,
    TaskState.failed,
  ]) {
    test('child deadline ordering preserves ${expected.wire}', () async {
      final started = Completer<void>();
      var deadlineTimers = 0;
      var attemptDeadlineFired = false;
      final owner = scope(
        () => _Model((_, _, cancel) async* {
          started.complete();
          if (expected == TaskState.failed) throw const ModelError('deadline');
          await cancel.signal;
        }),
      );
      final outcome = await runZoned(
        () async {
          final task = runtime.dispatch(
            owner,
            request(
              'child-deadline',
              extra: {
                'watch': {
                  'deadlineMs': const Duration(hours: 1).inMilliseconds,
                },
              },
            ),
          );
          await started.future.timeout(const Duration(seconds: 5));
          if (expected == TaskState.cancelled) {
            return runtime.cancel(session, task.id);
          }
          return settled(task);
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, delay, callback) {
            // Keep the task-wide timer pending and deliver the child attempt
            // deadline first, regardless of wall-clock or scheduler jitter.
            if (delay > const Duration(minutes: 1) && ++deadlineTimers == 2) {
              return parent.createTimer(zone, Duration.zero, () {
                attemptDeadlineFired = true;
                callback();
              });
            }
            return parent.createTimer(zone, delay, callback);
          },
        ),
      );
      expect(deadlineTimers, 2);
      expect(attemptDeadlineFired, expected == TaskState.timedOut);
      expect(outcome['state'], expected.wire);
      expect(
        outcome['reason'],
        expected == TaskState.failed ? 'deadline' : expected.wire,
      );
    });
  }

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

  for (final capped in [false, true]) {
    test('nested local task respects the turn cap when set: $capped', () async {
      var attempts = 0;
      final model = _Model((history, _, _) async* {
        if (history.first['text'] == 'nested') {
          if (++attempts <= 24) {
            yield call('list_dir', {});
            return;
          }
          yield TextDelta('finished 24 tools');
        } else if (history.last['role'] != 'tool') {
          yield call('task_dispatch', {
            'target': 'subagent:reviewer',
            'title': 'nested',
            'prompt': 'nested',
            'workspaceMode': 'inherit_readonly',
            'wait': true,
          });
          return;
        } else {
          yield TextDelta('parent finished');
        }
        yield AttemptCompleted('endTurn', 'stop');
      });
      final owner = scope(() => model, maxTurns: capped ? 12 : null);
      expect(
        owner.environment.protectEvidence((value) => value).maxTurns,
        capped ? 12 : null,
      );
      final parent = runtime.dispatch(owner, request('parent'));
      expect((await settled(parent))['state'], 'succeeded');
      final nested = runtime
          .list(owner)
          .singleWhere((task) => task['parentTaskId'] == parent.id);
      expect(nested['state'], capped ? 'failed' : 'succeeded');
      expect(nested['progress'], {'completedTools': capped ? 12 : 24});
      expect(attempts, capped ? 12 : 25);
      if (capped) {
        expect(nested['reason'], 'Turn limit reached');
      } else {
        expect(nested['output'], 'finished 24 tools');
      }
    });
  }

  for (final kind in [
    'tokenBudget',
    'costBudget',
    'pendingSettlement',
    'fileToken',
    'fileCost',
    'missingFile',
    'missingSessionToken',
    'missingSessionCost',
    'fileReturnToken',
    'fileReturnCost',
  ]) {
    test(
      'disabled task tools retain tree usage and await settlement for $kind',
      () async {
        final file = kind.startsWith('file') || kind == 'missingFile';
        final db = ExampleStore();
        final absent = kind.startsWith('missingSession');
        final rebind = kind.startsWith('fileReturn');
        final cost = kind.endsWith('Cost') || kind == 'costBudget';
        if (!file) {
          await engine.close();
          engine = await HarnessEngine.stored(db, namespace: 'tree');
          runtime = engine.orchestrator!;
        }
        final sessions = SessionStore(store);
        final dir = sessions.create(workspace);
        final hosted = Sessions(ExampleStore());
        final key = await hosted.create(workspace: 'test');
        var durable = absent
            ? DurableSession.stored(hosted.session(key), engine: engine)
            : DurableSession(dir, store: sessions, engine: engine);
        addTearDown(durable.close);
        final pending = kind == 'pendingSettlement';
        const prices = {'inputPerMillion': 1, 'outputPerMillion': 1};
        if (pending || absent)
          await durable.setBudget(
            newId(),
            cost ? null : 300,
            cost ? 300 : null,
            prices,
          );
        final release = Completer<void>(),
            entered = Completer<void>(),
            commit = Completer<void>();
        final child = _Counted(200, (_, _, _) async* {
          if (pending) await release.future;
          yield UsageReported({
            'inputTokens': pending ? 10 : 190,
            'outputTokens': 10,
          });
          yield TextDelta('done');
          yield AttemptCompleted('endTurn', 'stop');
        });
        final initial = await durable.submit(
          newId(),
          'go',
          null,
          (_) async => true,
          outputReserve: 10,
          tokenBudget: kind == 'tokenBudget' || file && !cost ? 300 : null,
          costLimit: !absent && cost ? 300 : null,
          prices: prices,
          taskEnvironment: (_, _, _) => TaskEnvironment(
            workspace: workspace.resolveSymbolicLinksSync(),
            model: () => child,
            permissionMode: 'default',
            tools: {},
            outputReserve: 10,
          ),
          client: _Counted(40, (history, _, _) async* {
            yield UsageReported({'inputTokens': 10, 'outputTokens': 10});
            if (history.last['role'] != 'tool') {
              yield call('task_dispatch', {
                'target': 'subagent:reviewer',
                'title': 'check',
                'prompt': 'check',
                'workspaceMode': 'inherit_readonly',
                'wait': !pending,
              });
            } else {
              yield TextDelta('done');
              yield AttemptCompleted('endTurn', 'stop');
            }
          }),
        );
        final owner = absent ? key : p.basename(dir.path);
        if (pending) {
          expect(initial.status, 'completed');
          db.beforeCommit = (batch) async {
            if (batch.rows.any((e) => e['type'] == 'budgetSettled')) {
              entered.complete();
              await commit.future;
              throw StateError('settlement failed');
            }
          };
          release.complete();
          await entered.future.timeout(const Duration(seconds: 4));
          expect(
            Orchestrator.sessionUsage(
              null,
              Session.history(dir),
              budgets: runtime.tasks.budgets,
            ).tokens,
            250,
          );
        } else {
          expect(initial.status, 'paused');
          await runtime.wait(
            owner,
            (await durable.read()).pause!['taskWait'],
            Cancellation(),
          );
        }
        if (file) {
          await durable.close();
          await engine.close();
          if (kind == 'missingFile')
            File(
              p.join(store.path, 'tasks', 'budgets', '${initial.turnId}.jsonl'),
            ).deleteSync();
          durable = DurableSession(dir, store: sessions);
          addTearDown(durable.close);
        }
        if (absent) {
          await durable.close();
          await engine.close();
          durable = DurableSession.stored(hosted.session(key));
          addTearDown(durable.close);
        }
        if (rebind) {
          final middle = await durable.submit(
            newId(),
            '',
            null,
            (_) async => true,
            resume: true,
            outputReserve: 10,
            prices: prices,
            client: _Counted(40, (_, _, _) async* {
              yield UsageReported({'inputTokens': 40, 'outputTokens': 10});
              yield call('ask_user', {
                'question': 'pick',
                'options': [
                  {'id': 'a', 'label': 'first'},
                ],
              });
            }),
          );
          expect(middle.status, 'paused');
          final question =
              durable.transcript.pause!['checkpoint']['next']['questionId'];
          await durable.answer(question, newId(), choice: 'a');
          await durable.close();
          engine = HarnessEngine(taskDirectory: store);
          durable = DurableSession(dir, store: sessions, engine: engine);
          addTearDown(durable.close);
        }
        var attempts = 0;
        final next = durable.submit(
          newId(),
          pending ? 'next' : '',
          null,
          (_) async => true,
          resume: !pending,
          strictLimits: true,
          outputReserve: 10,
          prices: prices,
          client: _Counted(rebind ? 50 : 80, (_, _, _) async* {
            attempts++;
            yield TextDelta('unexpected');
            yield AttemptCompleted('endTurn', 'stop');
          }),
        );
        if (pending) {
          final checked = expectLater(next, throwsA(isA<HostFailure>()));
          await Future<void>.delayed(const Duration(milliseconds: 30));
          expect(attempts, 0);
          commit.complete();
          await checked;
          await expectLater(engine.close(), throwsA(isA<HostFailure>()));
          engine = HarnessEngine();
        } else if (absent || kind == 'missingFile') {
          await expectLater(next, throwsStateError);
        } else {
          final outcome = await next;
          expect(outcome.status, 'incomplete');
          expect(
            durable.transcript.finishes[outcome.turnId]?['limit'],
            file
                ? cost
                      ? 'costBudget'
                      : 'tokenBudget'
                : kind,
          );
        }
        expect(attempts, 0);
      },
    );
  }

  for (final hosted in [false, true])
    for (final cost in [false, true]) {
      for (final change in [
        'turn',
        'independent',
        'returned',
        'delayed',
        'lost',
      ]) {
        if (!hosted && (change == 'delayed' || change == 'lost')) continue;
        test(
          'older child sees newer turn charges change=$change hosted=$hosted cost=$cost',
          () async {
            if (hosted) {
              await engine.close();
              engine = await HarnessEngine.stored(
                ExampleStore(),
                namespace: 'jobs',
              );
              runtime = engine.orchestrator!;
            }
            final sessions = SessionStore(store);
            final dir = sessions.create(workspace);
            final db = ExampleStore();

            final saved = Sessions(db);
            final key = await saved.create(workspace: 'logical');
            DurableSession open({bool independent = false}) => hosted
                ? DurableSession.stored(
                    saved.session(key),
                    engine: independent ? null : engine,
                  )
                : DurableSession(
                    dir,
                    store: sessions,
                    engine: independent ? null : engine,
                  );
            final first = open();
            const prices = {'inputPerMillion': 1, 'outputPerMillion': 1};
            await first.setBudget(
              newId(),
              cost ? null : 300,
              cost ? 300 : null,
              prices,
            );
            final entered = Completer<void>(), release = Completer<void>();
            var calls = 0;
            final child = _Counted(
              90,
              (history, _, _) async* {
                calls++;
                yield UsageReported({'inputTokens': 10, 'outputTokens': 10});
                if (calls == 1) {
                  yield call('list_dir', {'path': '.'});
                } else {
                  yield TextDelta('unexpected');
                  yield AttemptCompleted('endTurn', 'stop');
                }
              },
              onCount: (messages) async {
                if (messages.last['role'] == 'tool') {
                  entered.complete();
                  await release.future;
                }
              },
            );
            final answer = await first.submit(
              newId(),
              'first',
              null,
              (_) async => true,
              outputReserve: 10,
              prices: prices,
              strictLimits: true,
              taskEnvironment: (_, _, _) => TaskEnvironment(
                workspace: workspace.path,
                model: () => child,
                permissionMode: 'default',
                tools: {'list_dir'},
                outputReserve: 10,
              ),
              client: _Counted(20, (history, _, _) async* {
                yield UsageReported({'inputTokens': 10, 'outputTokens': 10});
                if (history.last['role'] == 'tool') {
                  yield TextDelta('done');
                  yield AttemptCompleted('endTurn', 'stop');
                } else {
                  yield call('task_dispatch', {
                    'target': 'subagent:reviewer',
                    'title': 'child',
                    'prompt': 'list',
                    'workspaceMode': 'inherit_readonly',
                  });
                }
              }),
            );
            expect(answer.status, 'completed');
            await entered.future.timeout(const Duration(seconds: 4));
            await first.close();
            final next = open(independent: change == 'independent');
            if (change == 'returned' || change == 'independent') {
              final event = await next.setBudget(
                newId(),
                cost ? null : 120,
                cost ? 120 : null,
                prices,
              );
              if (change == 'returned')
                event[cost ? 'costMicros' : 'tokenBudget'] = 500;
            } else {
              final pending = change == 'delayed' || change == 'lost';
              final blocked = Completer<void>(), commit = Completer<void>();
              if (pending) {
                final lost = change == 'lost';
                db.beforeCommit = (batch) async {
                  if (batch.rows.any((row) => row['type'] == 'budgetSettled')) {
                    blocked.complete();
                    await commit.future;
                    if (lost) {
                      final key = db.data.keys.single;
                      final current = db.data[key]!;
                      db.data[key] = JournalData([
                        ...current.rows,
                        ...batch.rows,
                      ], blobs: current.blobs);
                    }
                    throw StateError('failed settlement');
                  }
                };
              }
              final result = next.submit(
                newId(),
                'second',
                null,
                (_) async => true,
                outputReserve: 10,
                prices: prices,
                strictLimits: true,
                client: _Counted(140, (_, _, _) async* {
                  yield UsageReported({
                    'inputTokens': pending ? 10 : 140,
                    'outputTokens': 10,
                  });
                  yield TextDelta('done');
                  yield AttemptCompleted('endTurn', 'stop');
                }),
              );
              if (pending) {
                final check = expectLater(result, throwsStateError);
                await blocked.future.timeout(const Duration(seconds: 3));
                release.complete();
                try {
                  final t = runtime.tasks.records.single;
                  await runtime
                      .wait(t.owner, {
                        'taskIds': [t.id],
                      }, Cancellation())
                      .timeout(const Duration(seconds: 3));
                } finally {
                  commit.complete();
                  await check;
                }
              } else {
                expect((await result).status, 'completed');
              }
            }
            await next.close();
            if (!release.isCompleted) release.complete();
            final task = runtime.tasks.records.single;
            await runtime
                .wait(task.owner, {
                  'taskIds': [task.id],
                }, Cancellation())
                .timeout(const Duration(seconds: 4));
            expect(calls, 1);
            expect(runtime.statusFor(task.owner, task.id)['state'], 'failed');
          },
        );
      }
    }
  for (final hosted in [false, true])
    for (final kind in ['tokenBudget', 'costBudget']) {
      test(
        'reopened session accounts for delegated $kind hosted=$hosted claims and settlements once',
        () async {
          final db = ExampleStore();
          Future<HarnessEngine> reopen() async => hosted
              ? HarnessEngine.stored(db, namespace: 'budget')
              : HarnessEngine(taskDirectory: store);
          if (hosted) {
            await engine.close();
            engine = await reopen();
            runtime = engine.orchestrator!;
          }
          const prices = {'inputPerMillion': 1, 'outputPerMillion': 1};
          final sessions = SessionStore(store);
          final directory = sessions.create(workspace);
          DurableSession open() =>
              DurableSession(directory, store: sessions, engine: engine);
          var durable = open();
          await durable.setBudget(
            newId(),
            kind == 'tokenBudget' ? 300 : null,
            kind == 'costBudget' ? 300 : null,
            prices,
          );

          final started = Completer<void>(), finish = Completer<void>();
          final child = _Counted(200, (_, _, cancel) async* {
            started.complete();
            await Future.any([finish.future, cancel.signal]);
            yield UsageReported({'inputTokens': 190, 'outputTokens': 10});
            yield TextDelta('done');
            yield AttemptCompleted('endTurn', 'stop');
          });
          TaskEnvironment environment(
            Set<String> tools,
            PolicyGate? gate,
            DateTime? deadline,
          ) => TaskEnvironment(
            workspace: workspace.resolveSymbolicLinksSync(),
            model: () => child,
            permissionMode: 'default',
            tools: const {'read_file'},
            outputReserve: 10,
          );
          Future<TurnOutcome> send(ModelClient client, {bool enabled = true}) =>
              durable.submit(
                newId(),
                'run',
                null,
                (_) async => false,
                client: client,
                outputReserve: 10,
                prices: prices,
                taskEnvironment: enabled ? environment : null,
                strictLimits: true,
              );
          try {
            final first = await send(
              _Counted(40, (history, _, _) async* {
                yield UsageReported({'inputTokens': 10, 'outputTokens': 10});
                if (history.last['role'] != 'tool') {
                  yield call('task_dispatch', {
                    'target': 'subagent:reviewer',
                    'title': 'detached',
                    'prompt': 'review',
                    'workspaceMode': 'inherit_readonly',
                  });
                } else {
                  yield TextDelta('dispatched');
                  yield AttemptCompleted('endTurn', 'stop');
                }
              }),
            );
            expect(first.status, 'completed');
            await started.future.timeout(const Duration(seconds: 5));
            await durable.close();
            durable = open();
            void checkUsage(int expected) {
              final used = Orchestrator.sessionUsage(
                hosted ? null : runtime.tasks.directory,
                Session.history(directory),
                budgets: hosted ? runtime.tasks.budgets : null,
              );
              expect(used, (tokens: expected, costMicros: expected));
            }

            checkUsage(250);
            var attempted = false;
            final second = _Counted(80, (_, _, _) async* {
              attempted = true;
              yield TextDelta('unexpected');
              yield AttemptCompleted('endTurn', 'stop');
            });
            final blocked = await send(second, enabled: !hosted);
            expect(blocked.status, 'incomplete');
            expect(durable.transcript.finishes[blocked.turnId]?['limit'], kind);
            expect(attempted, isFalse);
            finish.complete();
            final owner = p.basename(directory.path);
            final id = runtime.listSession(owner).single['taskId'] as String;
            await runtime
                .wait(owner, {
                  'taskIds': [id],
                }, Cancellation())
                .timeout(const Duration(seconds: 5));
            checkUsage(240);

            await durable.close();
            await engine.close();
            engine = await reopen();
            runtime = engine.orchestrator!;
            durable = open();
            checkUsage(240);
            final reopened = await send(second, enabled: !hosted);
            expect(reopened.status, 'incomplete');
            expect(
              durable.transcript.finishes[reopened.turnId]?['limit'],
              kind,
            );
            expect(attempted, isFalse);
          } finally {
            if (!finish.isCompleted) finish.complete();
            await durable.close();
          }
        },
      );
    }

  for (final change in [
    'child',
    'staged',
    'redirect',
    'mixed',
    'parent',
    'base',
    'expiry',
    'concurrent',
  ]) {
    test('merge revalidates after committing review intent: $change', () async {
      String git(List<String> args) {
        final result = Process.runSync('/usr/bin/git', [
          '-c',
          'user.name=Fixture',
          '-c',
          'user.email=test@localhost',
          ...args,
        ], workingDirectory: workspace.path);
        expect(result.exitCode, 0, reason: result.stderr.toString());
        return (result.stdout as String).trim();
      }

      git(['init', '-q']);
      File(p.join(workspace.path, 'a.txt')).writeAsStringSync('reviewed');
      git(['add', 'a.txt']);
      git(['commit', '--allow-empty', '-qm', 'base']);
      await engine.close();
      final db = ExampleStore();
      final manager = WorktreeManager(store);
      engine = await HarnessEngine.stored(
        db,
        namespace: 'jobs',
        worktrees: manager,
      );
      runtime = engine.orchestrator!;
      final owner = scope(
        () => _Model((_, _, _) async* {
          yield TextDelta('done');
          yield AttemptCompleted('endTurn', 'stop');
        }),
      );
      final task = await runtime.dispatchAsync(
        owner,
        request('merge', extra: {'workspaceMode': 'worktree'}),
      );
      final review = (await settled(task))['artifacts'];
      final entered = Completer<void>(), release = Completer<void>();
      db.beforeCommit = (batch) async {
        if (!entered.isCompleted &&
            batch.rows.any((row) => row['task']?['mergeIntent'] != null)) {
          entered.complete();
          await release.future;
        }
      };
      Future<String> merge() =>
          runtime.mergeAsync(session, task.id, review['tree']);
      final first = merge();
      await entered.future.timeout(const Duration(seconds: 5));
      final child = Directory(p.join(manager.directory.path, task.id));
      final unreviewed = File(
        p.join(change == 'child' ? child.path : workspace.path, 'unsaved'),
      );
      final tracked = File(p.join(child.path, 'a.txt'));
      switch (change) {
        case 'redirect':
          final moved = workspace.renameSync(p.join(root.path, 'previous'));
          Link(workspace.path).createSync(moved.path);
        case 'staged' || 'mixed':
          tracked.writeAsStringSync('only staged');
          git(['-C', child.path, 'add', 'a.txt']);
          tracked.writeAsStringSync(
            change == 'staged' ? 'reviewed' : 'separate edit',
          );
        case 'parent' || 'child':
          unreviewed.writeAsStringSync('do not delete');
        case 'expiry':
          runtime.tasks.update(task.id, {
            'artifactsExpireAt': DateTime.utc(2001).toIso8601String(),
          });
        case 'base':
          git(['commit', '--allow-empty', '-qm', 'advance']);
      }
      final before = git(['rev-parse', 'HEAD']);
      final second = change == 'concurrent' ? merge() : null;
      release.complete();
      if (second != null) {
        expect(await first, review['reviewCommit']);
        expect(await second, review['reviewCommit']);
        expect(git(['rev-parse', 'HEAD']), review['reviewCommit']);
        expect(child.existsSync(), isFalse);
      } else {
        await expectLater(first, throwsA(isA<ToolFailure>()));
        expect(git(['rev-parse', 'HEAD']), before);
        expect(child.existsSync(), isTrue);
        if (change == 'redirect') {
          runtime.sweep(DateTime.now().add(const Duration(days: 2)));
          expect(child.existsSync(), true);
        }
        if (change == 'staged' || change == 'mixed') {
          runtime.sweep(DateTime.now().add(const Duration(days: 2)));
          expect(git(['-C', child.path, 'show', ':a.txt']), 'only staged');
          expect(
            tracked.readAsStringSync(),
            change == 'staged' ? 'reviewed' : 'separate edit',
          );
        }
        if (change == 'child') {
          runtime.sweep(DateTime.now().add(const Duration(days: 2)));
          expect(unreviewed.readAsStringSync(), 'do not delete');
        }
      }
    });
  }

  for (final stored in [false, true])
    test(
      'worktree alias switch cannot stage or remove another checkout stored=$stored',
      () async {
        String git(Directory cwd, List<String> args) {
          final result = Process.runSync(
            '/usr/bin/git',
            args,
            workingDirectory: cwd.path,
          );
          expect(result.exitCode, 0, reason: result.stderr.toString());
          return (result.stdout as String).trim();
        }

        git(workspace, ['init', '-q']);
        git(workspace, [
          '-c',
          'user.name=Fixture',
          '-c',
          'user.email=test@localhost',
          'commit',
          '--allow-empty',
          '-qm',
          'base',
        ]);
        await engine.close();
        final db = ExampleStore();
        final other = Directory(p.join(root.path, 'other'))..createSync();
        final alias = Link(p.join(root.path, 'active'))..createSync(store.path);
        Future<HarnessEngine> open() async => !stored
            ? HarnessEngine(taskDirectory: Directory(alias.path))
            : HarnessEngine.stored(
                db,
                namespace: 'aliases',
                worktrees: WorktreeManager(Directory(alias.path)),
              );
        engine = await open();
        runtime = engine.orchestrator!;
        final entered = Completer<void>(), release = Completer<void>();
        final owner = scope(
          () => _Model((_, _, _) async* {
            entered.complete();
            await release.future;
            yield TextDelta('done');
            yield AttemptCompleted('endTurn', 'stop');
          }),
        );
        final task = await runtime.dispatchAsync(
          owner,
          request('alias', extra: {'workspaceMode': 'worktree'}),
        );
        await entered.future.timeout(const Duration(seconds: 5));
        final original = Directory(p.join(store.path, 'worktrees', task.id));
        final second = Directory(p.join(other.path, 'worktrees', task.id))
          ..createSync(recursive: true);
        git(second, ['init', '-q']);
        final note = File(p.join(second.path, 'note'))
          ..writeAsStringSync('staged');
        git(second, ['add', 'note']);
        note.writeAsStringSync('unstaged');
        // A pre-existing copy makes a redirected append appear successful.
        final snapshots = <File, String>{};
        if (!stored) {
          for (final file in ['index.json', '${task.id}/events.jsonl']) {
            final copy = File(p.join(other.path, 'tasks', file));
            copy.parent.createSync(recursive: true);
            File(p.join(store.path, 'tasks', file)).copySync(copy.path);
            snapshots[copy] = copy.readAsStringSync();
          }
        }
        alias.updateSync(other.path);
        release.complete();
        final result = await settled(task);
        void verifySecond() {
          for (final entry in snapshots.entries) {
            expect(
              entry.key.readAsStringSync() == entry.value,
              true,
              reason: p.basename(entry.key.path),
            );
          }
          expect(note.existsSync(), true);
          expect(git(second, ['show', ':note']), 'staged');
          expect(note.readAsStringSync(), 'unstaged');
        }

        verifySecond();
        expect(result['reason'], 'workspaceChanged');
        expect(result['cleanupPending'], true);
        await engine.close();
        if (stored) {
          engine = await open();
          engine.orchestrator!.sweep();
          verifySecond();
          await engine.close();
        }
        expect(original.existsSync(), true);
        alias.updateSync(store.path);
        engine = await open();
        final recovered = engine.orchestrator!.statusFor(session, task.id);
        expect(recovered['state'], 'failed');
        expect(recovered['reason'], 'workspaceChanged');
        expect(recovered['cleanupPending'], false);
        expect(original.existsSync(), false);
        verifySecond();
      },
    );

  test(
    'child approval is rejected when parent preflight tightens a still-asking permissionMode',
    () async {
      void git(List<String> args) {
        final result = Process.runSync(
          '/usr/bin/git',
          args,
          workingDirectory: workspace.path,
        );
        expect(result.exitCode, 0, reason: result.stderr.toString());
      }

      git(['init', '-q']);
      git([
        '-c',
        'user.name=Test',
        '-c',
        'user.email=test@localhost',
        'commit',
        '--allow-empty',
        '-qm',
        'base',
      ]);
      final proposed = Completer<Json>();
      var checked = false;
      late final HarnessPolicy gate;
      gate = createPolicy(
        PolicyOptions(permissionMode: 'acceptEdits'),
        Workspace(workspace),
        null,
        store,
        const [],
        (_) {},
        check: (_) async {
          checked = true;
          gate.permissionMode = 'default';
        },
      );
      final model = _Model((history, _, _) async* {
        if (history.last['role'] != 'tool') {
          yield call('write_file', {
            'path': 'denied.txt',
            'content': 'rejected',
          });
        } else {
          yield TextDelta(jsonEncode(history.last['result']));
          yield AttemptCompleted('endTurn', 'stop');
        }
      });
      final owner = scope(
        () => model,
        gate: gate,
        externalApprovals: true,
        observe: (event) {
          if (event['type'] == 'approvalRequested') proposed.complete(event);
        },
      );
      final child = runtime.dispatch(
        owner,
        request(
          'write',
          target: 'subagent:coder',
          extra: {'workspaceMode': 'worktree'},
        ),
      );
      final approval = await proposed.future.timeout(
        const Duration(seconds: 5),
      );
      expect(gate.permissionMode, 'acceptEdits');
      final origin = approval['origin'] as Json;
      expect(
        engine.approvals.submit(
          approvalId: approval['approvalId'],
          payloadDigest: approval['payloadDigest'],
          origin: (
            sessionId: origin['sessionId'],
            runId: origin['runId'],
            toolCallId: origin['toolCallId'],
          ),
          response: (grant: 'once', reason: null),
        ),
        ApprovalReceipt.applied,
      );
      await Future<void>.delayed(Duration.zero);
      final outcome = await settled(child);
      expect(checked, isTrue);
      expect(
        jsonDecode(outcome['output']),
        containsPair('cause', 'permissionModeTightened'),
      );
      expect(outcome['artifacts']['changedFiles'], isEmpty);
    },
    skip: !Platform.isMacOS,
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

class _Counted extends _Model implements TokenCounter {
  _Counted(this.count, super.script, {this.onCount});
  final Future<void> Function(List<Json>)? onCount;
  final int count;

  @override
  Future<int> countInput(
    List<Json> messages,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async {
    await onCount?.call(messages);
    return count;
  }
}

class _Snapshots implements SessionRepository {
  _Snapshots(this.repo);
  final SessionRepository repo;
  @override
  Future<List<Json>> history() => repo.history();
  @override
  Future<SessionJournal> open({String Function(String)? redact}) async =>
      _SnapshotJournal(await repo.open(redact: redact));
}

class _SnapshotJournal extends SessionJournal implements BufferedEventLog {
  _SnapshotJournal(this.base);
  final SessionJournal base;
  @override
  List<Json> get rows => List.unmodifiable(base.rows);
  @override
  int get length => base.length;
  @override
  String get sessionId => base.sessionId;
  @override
  String Function(String)? get redact => base.redact;
  @override
  Continuations get continuations => base.continuations;
  @override
  void append(Json row) => base.append(row);
  @override
  void appendCheckpointAudit(Json row) => base.appendCheckpointAudit(row);
  @override
  void syncCheckpointAudit() => base.syncCheckpointAudit();
  @override
  void afterCommit(void Function() notify) => base.afterCommit(notify);
  @override
  Future<void> flush() => (base as BufferedEventLog).flush();
  @override
  FutureOr<void> close() => base.close();
}
