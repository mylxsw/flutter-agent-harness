import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleStore;

const prices = {'inputPerMillion': 1, 'outputPerMillion': 1};
Json job(int n) => {
  'target': 'subagent:reviewer',
  'title': 'worker $n',
  'prompt': 'job $n',
  'workspaceMode': 'inherit_readonly',
};

class _Client implements ModelClient, TokenCounter {
  _Client({
    this.count = 40,
    this.actual = 20,
    this.jobs = 0,
    this.dispatch,
    this.block,
    this.onStart,
    this.echo = false,
  });
  final int count, actual, jobs;
  final bool echo;
  final Json? dispatch;
  final Future<void> Function()? block;
  final void Function()? onStart;
  int calls = 0;
  final requests = <List<Json>>[];
  @override
  String get adapter => 'test';
  @override
  Future<int> countInput(
    List<Json> messages,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async {
    if (calls > 0) await block?.call();
    return calls == 0 ? count : 20;
  }

  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    requests.add(history.toList());
    calls++;
    onStart?.call();
    yield UsageReported({'inputTokens': actual - 10, 'outputTokens': 10});
    if (calls == 1 && jobs > 0) {
      for (int i = 0; i < jobs; i++) {
        yield CallFragment(
          i,
          jsonEncode(dispatch ?? job(i)),
          name: 'task_dispatch',
          id: 'task$i',
        );
      }
      yield AttemptCompleted('toolUse', 'tool_use');
    } else if (calls == 1 && (block != null || echo)) {
      yield CallFragment(0, '{}', name: echo ? 'echo' : 'list_dir', id: 'read');
      yield AttemptCompleted('toolUse', 'tool_use');
    } else {
      yield TextDelta('done');
      yield AttemptCompleted('endTurn', 'stop');
    }
  }
}

class _CutClient extends _Client {
  _CutClient({this.first});
  final Json? first;

  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    calls++;
    yield UsageReported({'inputTokens': 10, 'outputTokens': 10});
    if (calls < 3) {
      yield TextDelta('before task $calls');
      yield CallFragment(
        0,
        jsonEncode(calls == 1 ? first ?? job(calls) : job(calls)),
        name: 'task_dispatch',
        id: 'call-$calls',
      );
      yield AttemptCompleted('toolUse', 'tool_use');
    } else {
      yield TextDelta('finished');
      yield AttemptCompleted('endTurn', 'stop');
    }
  }
}

class _Partial extends _Client {
  _Partial(this.stop) : super(count: 20);
  final Cancellation? stop;
  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    calls++;
    yield UsageReported({'inputTokens': 90});
    yield UsageReported({'outputTokens': 20});
    if (stop == null)
      throw const ModelError('transient', retryAfter: Duration.zero);
    stop!.cancel();
    await cancel.signal;
  }
}

class _Fragment extends _Client {
  _Fragment(this.outcome, this.stop) : super(count: 20);
  final String outcome;
  final Cancellation stop;
  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    calls++;
    yield UsageReported({'inputTokens': 20});
    if (outcome == 'duplicate') yield CallFragment(0, '', name: 'echo');
    yield CallFragment(
      0,
      jsonEncode({'text': 'x' * 150}),
      name: outcome == 'missing' ? null : 'echo',
    );
    if (outcome == 'abort') {
      stop.cancel();
      await cancel.signal;
    } else if (outcome == 'retry') {
      throw const ModelError('transient', retryAfter: Duration.zero);
    } else {
      yield AttemptCompleted('toolUse', 'tool_use');
    }
  }
}

void main() {
  for (final stored in [true, false]) {
    late Directory root, work;
    late DurableSession session;
    late HarnessEngine engine;
    late String owner;
    late ExampleStore db, ledgerStore;
    late Directory path;
    group('admission stored=$stored', () {
      setUp(() async {
        root = Directory.systemTemp.createTempSync('admission-');
        work = Directory('${root.path}/work')..createSync();
        final files = SessionStore(Directory('${root.path}/sessions'));
        db = ExampleStore();
        ledgerStore = ExampleStore();
        final sessions = Sessions(db);
        engine = stored
            ? await HarnessEngine.stored(ledgerStore, namespace: 'tasks')
            : HarnessEngine(taskDirectory: files.directory);
        path = files.create(work);
        session = stored
            ? DurableSession.stored(
                sessions.session(await sessions.create()),
                engine: engine,
              )
            : DurableSession(path, store: files, engine: engine);
        owner = (await session.read()).events.first['sessionId'];
      });
      tearDown(() async {
        await session.close();
        await engine.close();
        root.deleteSync(recursive: true);
      });
      TaskEnvironment env(ModelClient Function() create) => TaskEnvironment(
        workspace: work.path,
        model: create,
        permissionMode: 'default',
        tools: {'list_dir'},
        outputReserve: 10,
      );
      Future<void> reopen() async {
        await session.close();
        await engine.close();
        final files = SessionStore(path.parent);
        engine = stored
            ? await HarnessEngine.stored(ledgerStore, namespace: 'tasks')
            : HarnessEngine(taskDirectory: files.directory);
        session = stored
            ? DurableSession.stored(Sessions(db).session(owner), engine: engine)
            : DurableSession(path, store: files, engine: engine);
      }

      if (stored)
        test(
          'b316ce8 mixed checkpoint requires the original task charges',
          () async {
            final rows =
                (jsonDecode(
                          File(
                            'test/fixtures/tasks-b316ce8.json',
                          ).readAsStringSync(),
                        )
                        as List)
                    .cast<Json>();
            final id = rows.first['sessionId'] as String;
            db.data[(collection: 'sessions', id: id)] = JournalData(rows);
            final solo = DurableSession.stored(Sessions(db).session(id));
            addTearDown(solo.close);
            final client = _Client();
            await expectLater(
              solo.submit(
                'last',
                '',
                null,
                (_) async => true,
                resume: true,
                client: client,
                outputReserve: 10,
              ),
              throwsStateError,
            );
            expect(client.calls, 0);
          },
        );

      if (!stored)
        test(
          'failed first reservation never publishes a task dependency',
          () async {
            await engine.close();
            engine = await HarnessEngine.stored(
              ledgerStore,
              namespace: 'tasks',
            );
            await session.setBudget('cap', 100, null, null);
            final client = _Client();
            ledgerStore.beforeCommit = (batch) async {
              if (batch.rows.any((r) => r['type'] == 'budgetReserved'))
                throw StateError('injected');
            };
            await expectLater(
              session.submit(
                'one',
                'go',
                null,
                (_) async => true,
                client: client,
                outputReserve: 10,
                orchestrator: engine.orchestrator,
                taskEnvironment: (_, _, _) => env(() => _Client()),
              ),
              throwsA(isA<HostFailure>()),
            );
            expect(client.calls, 0);
            await expectLater(engine.close(), throwsA(isA<HostFailure>()));
            ledgerStore.beforeCommit = null;
            engine = await HarnessEngine.stored(
              ledgerStore,
              namespace: 'tasks',
            );
            await session.recover();
            final next = await session.submit(
              'two',
              'again',
              null,
              (_) async => true,
              client: client,
              outputReserve: 10,
              orchestrator: engine.orchestrator,
            );
            expect(next.status, 'completed');
            expect(
              (await session.read()).events.where(
                (e) => e['type'] == 'budgetReserved',
              ),
              hasLength(1),
            );
            expect(client.calls, 1);
          },
        );
      test('mixed backends commit the task ledger first', () async {
        await engine.close();
        Future<HarnessEngine> mixed() async => stored
            ? HarnessEngine(taskDirectory: path.parent)
            : await HarnessEngine.stored(ledgerStore, namespace: 'tasks');
        engine = await mixed();
        final runtime = engine.orchestrator!;
        var childStarts = 0;
        await session.submit(
          'first',
          'go',
          (_, _) async => Reply.calls([
            for (final i in [0, 1])
              RequestedTool('task_dispatch', {...job(i), 'wait': true}),
          ]),
          (_) async => true,
          orchestrator: runtime,
          taskEnvironment: (_, _, _) => env(() {
            childStarts++;
            return _Client();
          }),
        );
        await runtime.wait(owner, {
          'taskIds': [runtime.tasks.records.single.id],
        }, Cancellation());
        await session.setBudget('cap', 100, null, null);
        final client = _Client();
        final fault = stored ? db : ledgerStore;
        final bindingError = StateError('failed binding');
        var bindingFailures = 0;
        fault.beforeCommit = (batch) async {
          if (batch.rows.any(
            (e) => e['type'] == (stored ? 'taskTreeBound' : 'taskTreeOpened'),
          )) {
            bindingFailures++;
            throw bindingError;
          }
        };
        await expectLater(
          session.submit(
            'second',
            '',
            null,
            (_) async => true,
            resume: true,
            client: client,
            orchestrator: runtime,
            outputReserve: 10,
            taskEnvironment: (_, _, _) => env(() {
              childStarts++;
              return _Client();
            }),
          ),
          throwsA(stored ? isA<StateError>() : isA<HostFailure>()),
        );
        fault.beforeCommit = null;
        if (!stored) {
          await expectLater(engine.close(), throwsA(isA<HostFailure>()));
        } else {
          await engine.close();
        }
        expect(bindingFailures, 1);
        expect(childStarts, 1);
        expect(client.calls, 0);
        expect(
          (await session.read()).events.where(
            (e) => e['type'] == 'taskTreeBound',
          ),
          isEmpty,
        );
        engine = await mixed();
        await session.recover();
        final next = await session.submit(
          'again',
          'hi',
          null,
          (_) async => true,
          client: client,
          orchestrator: engine.orchestrator,
          outputReserve: 10,
        );
        expect(next.status, 'completed');
        expect(engine.orchestrator!.tasks.records, hasLength(1));
      });
      for (final outcome in [
        'success',
        'abort',
        'retry',
        'missing',
        'duplicate',
      ]) {
        test('meter tool output without provider count $outcome', () async {
          const rates = {'inputPerMillion': 1, 'outputPerMillion': 3};
          await session.setBudget('cap', null, 100, rates);
          final token = Cancellation();
          final client = _Fragment(outcome, token);
          var invoked = 0;
          await session.submit(
            'one',
            'go',
            null,
            (_) async => true,
            client: client,
            prices: rates,
            strictLimits: true,
            outputReserve: 10,
            cancel: token,
            tools: {
              'echo': Tool((args) {
                invoked++;
                return {};
              }),
            },
          );
          final rows = (await session.read()).events;
          final actual = rows.firstWhere(
            (e) => e['type'] == 'budgetSettled',
          )['actual'];
          expect(actual['tokens'], greaterThan(70));
          expect(actual['costMicros'], 20 + 3 * (actual['tokens'] - 20));
          expect(client.calls, 1);
          expect(invoked, 0);
        });
      }

      if (stored)
        test('a committed release wins over a parent crash estimate', () async {
          await session.setBudget('cap', 100, 100, prices);
          final token = Cancellation();
          final client = _Client();
          db.beforeCommit = (batch) async {
            if (batch.rows.any((e) => e['type'] == 'budgetReleased'))
              throw StateError('lost release');
          };
          await expectLater(
            session.submit(
              'one',
              'go',
              null,
              (_) async => true,
              client: client,
              prices: prices,
              cancel: token,
              outputReserve: 10,
              taskEnvironment: (_, _, _) => env(() => _Client()),
              onEvent: (e) {
                if (e['type'] == 'modelRequested') token.cancel();
              },
            ),
            throwsStateError,
          );
          expect(client.calls, 0);
          db.beforeCommit = null;
          await reopen();
          await session.recover();
          final usage = Orchestrator.sessionUsage(
            null,
            (await session.read()).events,
            budgets: engine.orchestrator!.tasks.budgets,
          );
          expect(usage, (tokens: 0, costMicros: 0));
          final next = await session.submit(
            'next',
            'go',
            null,
            (_) async => true,
            client: _Client(count: 80),
            prices: prices,
            outputReserve: 10,
          );
          expect(next.status, 'completed');
        });

      test('waiting child adopts the new owner before the turn hook', () async {
        await session.setBudget('cap', 5000, null, null);
        final count = Completer<void>(), go = Completer<void>();
        final child = _Client(
          block: () async {
            count.complete();
            await go.future;
          },
        );
        await session.submit(
          'one',
          'go',
          null,
          (_) async => true,
          client: _Client(jobs: 1),
          outputReserve: 10,
          taskEnvironment: (_, _, _) => env(() => child),
        );
        await count.future;
        final tasks = engine.orchestrator!;
        final writer = await session.repository.open();
        go.complete();
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(child.calls, 1);
        await writer.close();
        var complete = false;
        await session.submit(
          'next',
          'hi',
          null,
          (_) async => true,
          client: _Client(),
          outputReserve: 10,
          hooks: SessionHooks(
            beforeTurn: (_, _) async {
              await tasks
                  .wait(owner, {
                    'taskIds': [tasks.tasks.records.single.id],
                  }, Cancellation())
                  .timeout(const Duration(seconds: 2));
              complete = true;
              return const HookDecision.allow();
            },
          ),
        );
        expect(complete, isTrue);
        expect(child.calls, 2);
      });

      test(
        'metered child starts before any parent reservation on replay',
        () async {
          final r = await session.submit(
            'one',
            'go',
            (_, _) async => Reply.calls([
              for (final i in [0, 1])
                RequestedTool('task_dispatch', {...job(i), 'wait': true}),
            ]),
            (_) async => true,
            taskEnvironment: (_, _, _) => env(() => _Client()),
          );
          expect(r.status, 'paused');
          Future<void> waitAll() async {
            final t = engine.orchestrator!;
            await t.wait(owner, {
              'taskIds': [for (final c in t.tasks.records) c.id],
              'mode': 'all',
            }, Cancellation());
          }

          await waitAll();
          await reopen();
          await session.setBudget('cap', 100, null, null);
          final model = _Client();
          final next = await session.submit(
            'second',
            '',
            null,
            (_) async => true,
            resume: true,
            client: model,
            outputReserve: 10,
            taskEnvironment: (_, _, _) => env(() => _Client(actual: 80)),
          );
          expect(next.status, 'paused');
          await waitAll();
          expect(engine.orchestrator!.tasks.records, hasLength(2));
          expect(model.calls, 0);
          await engine.close();
          final solo = stored
              ? DurableSession.stored(Sessions(db).session(owner))
              : DurableSession(path, store: SessionStore(path.parent));
          addTearDown(solo.close);
          final pending = solo.submit(
            'last',
            '',
            null,
            (_) async => true,
            client: model,
            resume: true,
            outputReserve: 10,
          );
          if (stored) {
            await expectLater(pending, throwsStateError);
          } else {
            expect((await pending).status, 'paused');
          }
          expect(model.calls, 0);
        },
      );

      for (final disable in [false, true])
        test(
          'active unmetered task cannot silently inherit a metered parent disable=$disable',
          () async {
            final count = Completer<void>(), go = Completer<void>();
            final child = _Client(
              block: () async {
                count.complete();
                await go.future;
              },
            );
            var n = 0;
            final r = await session.submit(
              'one',
              'go',
              (_, _) async => Reply.calls([
                RequestedTool('task_dispatch', job(0)),
                RequestedTool('task_dispatch', {...job(1), 'wait': true}),
              ]),
              (_) async => true,
              taskEnvironment: (_, _, _) =>
                  env(() => n++ == 0 ? child : _Client()),
            );
            expect(r.status, 'paused');
            final tasks = engine.orchestrator!;
            await count.future;
            final ids = tasks.tasks.records.map((e) => e.id).toList();
            await tasks.wait(owner, {
              'taskIds': [ids.last],
            }, Cancellation());
            await session.setBudget('cap', 1000, null, null);
            final model = _Client(jobs: disable ? 0 : 1);
            Future<TurnOutcome> resume() => session.submit(
              'second',
              '',
              null,
              (_) async => true,
              resume: true,
              client: model,
              outputReserve: 10,
              taskEnvironment: disable
                  ? null
                  : (_, _, _) => env(() => _Client()),
            );
            try {
              final prefix = (await session.read()).events.length;
              await expectLater(resume(), throwsStateError);
              expect((await session.read()).events, hasLength(prefix));
              expect(model.calls, 0);
            } finally {
              go.complete();
            }
            await tasks.wait(owner, {
              'taskIds': [ids.first],
            }, Cancellation());
            final finished = await resume();
            expect(finished.status, 'completed');
            expect(finished.code, 0);
            if (disable) {
              expect(model.requests.single.last['result']['output'], 'done');
              expect(model.requests.single.last['result']['taskId'], ids.last);
            }
            expect(tasks.tasks.records, hasLength(disable ? 2 : 3));
          },
        );

      for (final stop in [true, false]) {
        test(
          'reported usage survives abort=$stop with output pricing',
          () async {
            const rates = {'inputPerMillion': 1, 'outputPerMillion': 3};
            await session.setBudget('cap', 100, 100, rates);
            final token = Cancellation();
            final client = _Partial(stop ? token : null);
            final result = await session.submit(
              'one',
              'go',
              null,
              (_) async => true,
              client: client,
              outputReserve: 10,
              prices: rates,
              cancel: token,
            );
            expect(client.calls, 1);
            expect(result.status, stop ? 'cancelled' : 'paused');
            final rows = (await session.read()).events;
            expect(
              rows.singleWhere((e) => e['type'] == 'budgetSettled')['actual'],
              {'tokens': 110, 'costMicros': 150},
            );
          },
        );
      }
      for (final cost in [true, false]) {
        if (stored)
          test(
            'tree settlement survives missing parent receipt cost=$cost',
            () async {
              await session.setBudget(
                'cap',
                cost ? null : 100,
                cost ? 100 : null,
                prices,
              );
              db.beforeCommit = (batch) async {
                if (batch.rows.any((e) => e['type'] == 'budgetSettled'))
                  throw StateError('lost settlement');
              };
              await expectLater(
                session.submit(
                  'one',
                  'go',
                  null,
                  (_) async => true,
                  client: _Client(actual: 110),
                  taskEnvironment: (_, _, _) => env(() => _Client()),
                  prices: prices,
                  outputReserve: 10,
                ),
                throwsStateError,
              );
              db.beforeCommit = null;
              await reopen();
              await session.recover();
              final standalone = DurableSession.stored(
                Sessions(db).session(owner),
              );
              final model = _Client(count: 20);
              try {
                await expectLater(
                  standalone.submit(
                    'missing',
                    'again',
                    null,
                    (_) async => true,
                    client: model,
                    outputReserve: 10,
                    prices: prices,
                  ),
                  throwsStateError,
                );
              } finally {
                await standalone.close();
              }
              final next = await session.submit(
                'two',
                'again',
                null,
                (_) async => true,
                client: model,
                outputReserve: 10,
                prices: prices,
              );
              expect(model.calls, 0);
              expect(next.status, 'paused');
              final usage = Orchestrator.sessionUsage(
                null,
                (await session.read()).events,
                budgets: engine.orchestrator!.tasks.budgets,
              );
              expect(usage.tokens, 110);
              expect(usage.costMicros, 110);
            },
          );
      }
      for (final cancel in [false, true]) {
        test(
          'independent lease during detached budget admission cancel=$cancel',
          () async {
            await session.setBudget('cap', 5000, null, null);
            final count = Completer<void>(), go = Completer<void>();
            final child = _Client(
              block: () async {
                count.complete();
                await go.future;
              },
            );
            final r = await session.submit(
              'one',
              'go',
              null,
              (_) async => true,
              client: _Client(jobs: 1),
              outputReserve: 10,
              taskEnvironment: (_, _, _) => env(() => child),
            );
            expect(r.status, 'completed');
            await count.future;
            final task = engine.orchestrator!;
            final id = task.tasks.records.single.id;
            final release = Completer<void>(), acquired = Completer<void>();
            Future<void> hold() async {
              if (stored) {
                final second = DurableSession.stored(
                  Sessions(db).session(owner),
                );
                db.beforeCommit = (batch) async {
                  acquired.complete();
                  await release.future;
                };
                try {
                  await second.setBudget('update', 4000, null, null);
                } finally {
                  await second.close();
                  db.beforeCommit = null;
                }
              } else {
                final writer = await FileSessionRepository(path).open();
                acquired.complete();
                try {
                  await release.future;
                } finally {
                  writer.close();
                }
              }
            }

            final held = hold();
            await acquired.future;
            go.complete();
            try {
              await Future<void>.delayed(const Duration(milliseconds: 80));
              expect(child.calls, 1);
              expect(task.statusFor(owner, id)['state'], 'running');
              if (cancel)
                await task
                    .cancel(owner, id)
                    .timeout(const Duration(seconds: 2));
            } finally {
              release.complete();
              await held;
            }
            await task.wait(owner, {
              'taskIds': [id],
            }, Cancellation());
            expect(child.calls, cancel ? 1 : 2);
            expect(
              task.statusFor(owner, id)['state'],
              cancel ? 'cancelled' : 'succeeded',
            );
          },
        );
      }
      final waiting = {...job(0), 'wait': true};
      final reused = {...job(0), 'idempotencyKey': 'reuse', 'wait': false};
      final other = {...job(1), 'idempotencyKey': 'other', 'wait': true};
      void installHistory(List<Json> rows, [Directory? target]) {
        if (stored) {
          db.data[(
            collection: 'sessions',
            id: rows.first['sessionId'] as String,
          )] = JournalData(
            rows,
          );
        } else {
          File(
            '${(target ?? path).path}/events.jsonl',
          ).writeAsStringSync(rows.map((r) => '${jsonEncode(r)}\n').join());
        }
      }

      test(
        '5c32c6e cancelled wait needs a matching terminal receipt',
        () async {
          // Real pre-fix history, captured after the second budget pause.
          // Only the fixture workspace and file session envelope differ.
          final source = File(
            'test/fixtures/tasks-5c32c6e.jsonl',
          ).readAsLinesSync();
          final model = _Client();
          Future<TurnOutcome> retry([String? corrupt]) async {
            final rows = source
                .map((line) => jsonDecode(line) as Json)
                .toList();
            if (!stored)
              rows.first['workspace'] = work.resolveSymbolicLinksSync();
            final actualOwner = rows.first['sessionId'] as String;
            if (corrupt != null) {
              final receipt = rows.lastWhere(
                (r) => r['type'] == 'toolFinished',
              )['result'];
              receipt[corrupt] = corrupt == 'state' ? 'running' : 'unrelated';
            }
            installHistory(rows);
            final legacy = stored
                ? DurableSession.stored(
                    Sessions(db).session(actualOwner),
                    engine: engine,
                  )
                : DurableSession(
                    path,
                    store: SessionStore(path.parent),
                    engine: engine,
                  );
            try {
              await legacy.setBudget('raise', 300, null, null);
              return await legacy.submit(
                'final',
                '',
                null,
                (_) async => true,
                client: model,
                resume: true,
                outputReserve: 10,
                taskEnvironment: (_, _, _) =>
                    env(() => throw StateError('unexpected dispatch')),
              );
            } finally {
              await legacy.close();
            }
          }

          for (final field in [
            'sessionId',
            'rootRunId',
            'runId',
            'parentTaskId',
            'taskId',
            'idempotencyKey',
            'requestDigest',
            'state',
          ]) {
            await expectLater(
              retry(field),
              throwsA(
                isA<StateError>().having(
                  (e) => e.message,
                  'message',
                  'Missing task reservations',
                ),
              ),
            );
          }
          expect(model.calls, 0);
          expect((await retry()).status, 'completed');
          expect(model.calls, 1);
          expect(engine.orchestrator!.tasks.records, isEmpty);
        },
      );

      for (final change in [
        'target',
        'expand',
        'mode',
        'order',
        'unchanged',
        'removed',
        'legacy',
        'unknown',
        'disabled',
      ])
        test('bound task_wait survives resume: $change', () async {
          final tasks = engine.orchestrator!;
          final gates = [Completer<void>(), Completer<void>()];
          var started = 0;
          TaskEnvironment environment() => env(() {
            final gate = gates[started++];
            return _Client(block: () => gate.future);
          });
          var round = 0;
          final ids = <String>[];
          final changed = const {
            'target',
            'expand',
            'mode',
            'order',
          }.contains(change);
          Future<TurnOutcome> run({
            Json? modified,
            bool disabled = false,
          }) => session.submit(
            newId(),
            round == 0 ? 'start' : '',
            (_, _) async {
              switch (round++) {
                case 0:
                  return Reply.calls([
                    for (var i = 0; i < 2; i++)
                      RequestedTool('task_dispatch', job(i)),
                  ]);
                case 1:
                  ids.addAll(tasks.tasks.records.map((t) => t.id));
                  return Reply.call('task_wait', {
                    'taskIds':
                        const {'target', 'expand', 'removed'}.contains(change)
                        ? [ids.first]
                        : ids,
                  });
                default:
                  return Reply.answer('done');
              }
            },
            (_) async => true,
            resume: round != 0,
            taskEnvironment: disabled ? null : (_, _, _) => environment(),
            hooks: modified == null && !(change == 'removed' && round == 0)
                ? null
                : SessionHooks(
                    beforeToolCall: (e, _) {
                      if (e['name'] != 'task_wait') return HookDecision.allow();
                      if (modified != null)
                        return HookDecision.modify(modified);
                      return HookDecision.modify({
                        'taskIds': [ids.last],
                        'mode': 'any',
                      });
                    },
                  ),
          );
          try {
            expect((await run()).status, 'paused');
            gates.first.complete();
            await tasks.wait(owner, {
              'taskIds': [ids.first],
            }, Cancellation());
            final next = await run(
              modified: switch (change) {
                'target' => {
                  'taskIds': [ids.last],
                },
                'expand' => {'taskIds': ids},
                'order' => {'taskIds': ids.reversed.toList()},
                'mode' => {'taskIds': ids, 'mode': 'any'},
                'removed' => null,
                _ => {'taskIds': ids, 'mode': 'all'},
              },
            );
            gates.last.complete();
            await tasks.wait(owner, {'taskIds': ids}, Cancellation());
            if (next.status == 'paused') {
              if (change == 'legacy' || change == 'unknown') {
                // The old resume wrote a different call beside the original
                // wait. Only a matching prior checkpoint can repair it.
                final rows = (await session.read()).events;
                final saved = rows.last['checkpoint']['next']['calls'].first;
                saved['arguments'] = {
                  'taskIds': [ids.last],
                  'mode': 'any',
                };
                if (change == 'unknown') rows.last['taskWait']['mode'] = 'any';
                installHistory(rows);
              }
              await reopen();
              if (change == 'unknown') {
                await expectLater(run(), throwsStateError);
                expect((await session.read()).pause, isNotNull);
                return;
              }
              expect(
                (await run(disabled: change == 'disabled')).status,
                'completed',
              );
            }
            final result = (await session.read()).events.lastWhere(
              (r) => r['type'] == 'toolFinished' && r['name'] == 'task_wait',
            )['result'];
            if (!changed) {
              expect(next.status, 'paused');
              expect(
                (result['tasks'] as List).map((t) => t['taskId']),
                change == 'removed' ? [ids.last] : ids,
              );
            } else {
              expect(next.status, 'completed');
              expect(result['reason'], 'taskResumeMismatch');
              expect(result['executed'], false);
              expect(result.containsKey('tasks'), isFalse);
            }
            expect(started, 2);
          } finally {
            for (final g in gates) {
              if (!g.isCompleted) g.complete();
            }
          }
        });

      for (final mixed in [false, true])
        test(
          'legacy branch excludes later charges after cross-turn reuse mixed=$mixed',
          () async {
            await session.setBudget('initial', 500, 500, prices);
            final tasks = engine.orchestrator!;
            var starts = 0;
            Future<TurnOutcome> run(String key) => session.submit(
              key,
              'submit',
              null,
              (_) async => true,
              client: mixed && key == 'again'
                  ? _CutClient(first: reused)
                  : _Client(jobs: 1, dispatch: reused),
              prices: prices,
              outputReserve: 10,
              taskEnvironment: (_, _, _) => env(() {
                starts++;
                return _Client();
              }),
              hooks: SessionHooks(
                afterToolCall: (e, _) async {
                  await tasks.wait(owner, {
                    'taskIds': [e['result']['taskId']],
                  }, Cancellation());
                  if (key == 'again') await session.steerAsync('cut here');
                },
              ),
            );
            expect((await run('first')).status, 'completed');
            final second = await run('again');
            expect(second.status, 'completed');
            expect(starts, mixed ? 2 : 1);
            final runId = second.turnId;
            final cuts = (await session.read()).events
                .where((e) => e['type'] == 'inputApplied')
                .map((e) => e['sequence'] as int)
                .toList();
            expect(cuts, hasLength(mixed ? 2 : 1));
            Json old(Json row) => {...row}..remove('originScope');
            if (stored) {
              final key = ledgerStore.data.keys.single;
              final data = ledgerStore.data[key]!;
              ledgerStore.data[key] = JournalData([
                for (final row in data.rows)
                  if (row['budgetRun'] == runId) old(row) else row,
              ], blobs: data.blobs);
            } else {
              final file = File(
                '${tasks.tasks.directory.path}/budgets/$runId.jsonl',
              );
              final lines = file
                  .readAsLinesSync()
                  .map((s) => jsonEncode(old(jsonDecode(s))))
                  .join('\n');
              file.writeAsStringSync('$lines\n');
            }
            await reopen();
            final files = SessionStore(path.parent);
            final sessions = Sessions(db);
            Future<DurableSession> fork(String from, int sequence) async {
              final copy = stored
                  ? DurableSession.stored(
                      sessions.session(await sessions.branch(from, sequence)),
                      engine: engine,
                    )
                  : DurableSession(
                      files.branch(work, from, sequence),
                      store: files,
                      engine: engine,
                    );
              addTearDown(copy.close);
              return copy;
            }

            final ledger = engine.orchestrator!.tasks;
            Future<({int tokens, int costMicros})> charges(
              DurableSession target,
            ) async => Orchestrator.sessionUsage(
              stored ? null : ledger.directory,
              (await target.read()).events,
              budgets: stored ? ledger.budgets : null,
            );
            final last = await fork(owner, cuts.last);
            if (mixed) {
              // A new local child is now visible. We cannot split untagged
              // charges in this tree, so the full 80 plus 60 still counts.
              expect(await charges(last), (tokens: 140, costMicros: 140));
            }
            final copy = mixed
                ? await fork(
                    (await last.read()).events.first['sessionId'],
                    cuts.first,
                  )
                : last;
            final cost = await charges(copy);
            expect(cost.tokens, 80);
            expect(cost.costMicros, 80);
            // A cross-turn wait can be cancelled before the result. Its
            // binding, or an earlier receipt for an ID-only wait, still
            // attributes the child to the original turn.
            final rows = (await copy.read()).events;
            final index = rows.lastIndexWhere(
              (e) =>
                  e['type'] == 'toolFinished' && e['name'] == 'task_dispatch',
            );
            final receipt = rows[index]['result'] as Json;
            for (final bound in [true, false]) {
              final history = [
                for (final (n, e) in rows.indexed)
                  if (n == index)
                    {
                      'type': 'runPaused',
                      'runId': runId,
                      'taskWait': {
                        'taskIds': [receipt['taskId']],
                        if (bound) 'dispatch': receipt,
                      },
                    }
                  else if (!bound || e['type'] != 'toolFinished')
                    e,
              ];
              expect(
                Orchestrator.sessionUsage(
                  stored ? null : ledger.directory,
                  history,
                  budgets: stored ? ledger.budgets : null,
                ),
                cost,
              );
            }
            await copy.setBudget('below', 129, 129, prices);
            final model = _Client();
            final paused = await copy.submit(
              'small',
              'continue',
              null,
              (_) async => true,
              client: model,
              prices: prices,
              outputReserve: 10,
            );
            expect(paused.status, 'paused');
            expect(model.calls, 0);
            await copy.setBudget('exact', 130, 130, prices);
            final query = await copy.submit(
              'query',
              '',
              null,
              (_) async => true,
              client: model,
              resume: true,
              prices: prices,
              outputReserve: 10,
            );
            expect(query.status, 'completed');
            expect(await charges(copy), (tokens: 100, costMicros: 100));
            expect(model.calls, 1);
          },
        );
      for (final mode in [
        'removed',
        'changed',
        'reordered',
        'disabled',
        'legacy',
        'legacy policy',
        'closed',
        'missing proof',
        'missing wait',
        'corrupt',
        'legacy deadline',
        'deadline',
      ])
        test(
          'hooked wait keeps the admitted child after reopen: $mode',
          () async {
            var starts = 0;
            TaskEnvironment environment() => env(() {
              starts++;
              return _Client();
            });
            final first = await session.submit(
              'one',
              'start',
              (_, _) async => Reply.call('task_dispatch', waiting),
              (_) async => true,
              policy: mode == 'legacy policy' ? PolicyOptions() : null,
              hooks: SessionHooks(
                beforeToolCall: (e, _) => HookDecision.modify({
                  ...e['arguments'] as Json,
                  'idempotencyKey': 'reuse',
                }),
              ),
              taskEnvironment: (_, _, _) => environment(),
            );
            expect(first.status, 'paused');
            final tasks = engine.orchestrator!;
            final original = tasks.tasks.records.single.id;
            await tasks.wait(owner, {
              'taskIds': [original],
            }, Cancellation());
            final rows = (await session.read()).events;
            final wait = rows.last['taskWait'];
            final call = rows.last['checkpoint']['next']['calls'].first;
            expect(wait['dispatch']['taskId'], original);
            expect(call['arguments']['idempotencyKey'], 'reuse');
            final pending = rows.last['sequence'];
            if (mode == 'legacy' ||
                mode == 'legacy policy' ||
                mode == 'missing proof') {
              wait.remove('dispatch');
              call['arguments'] = waiting;
              if (mode != 'legacy')
                rows
                    .singleWhere((e) => e['type'] == 'taskDispatchRequested')
                    .remove('arguments');
              installHistory(rows);
            }
            if (mode == 'missing wait') {
              rows.last.remove('taskWait');
              installHistory(rows);
            }
            if (mode == 'corrupt') {
              wait['dispatch']['requestDigest'] = '0' * 64;
              installHistory(rows);
            }
            await reopen();
            var modelRequests = 0;
            Future<TurnOutcome> resume({DateTime? deadline}) => session.submit(
              newId(),
              '',
              (_, _) async {
                modelRequests++;
                return Reply.answer('done');
              },
              (_) async => true,
              deadline: deadline,
              resume: true,
              hooks: mode == 'reordered'
                  ? SessionHooks(
                      beforeToolCall: (e, _) => HookDecision.modify(
                        Map.fromEntries(
                          (e['arguments'] as Json).entries.toList().reversed,
                        ),
                      ),
                    )
                  : mode == 'changed'
                  ? SessionHooks(
                      beforeToolCall: (e, _) => HookDecision.modify({
                        ...e['arguments'] as Json,
                        'idempotencyKey': 'different',
                      }),
                    )
                  : null,
              taskEnvironment: mode == 'disabled'
                  ? null
                  : (_, _, _) => environment(),
            );
            if (mode == 'closed') await engine.close();
            if (mode == 'missing proof' ||
                mode == 'missing wait' ||
                mode == 'corrupt' ||
                (mode == 'closed' && stored)) {
              await expectLater(resume(), throwsStateError);
              expect((await session.read()).pause!['sequence'], pending);
              expect(starts, 1);
              return;
            }
            if (mode.endsWith('deadline')) {
              final late = await resume(
                deadline: DateTime.now().subtract(const Duration(seconds: 1)),
              );
              expect(late.status, 'paused');
              expect(modelRequests, 0);
              expect(starts, 1);
              expect(engine.orchestrator!.tasks.records.single.id, original);
              final history = (await session.read()).events;
              final checkpoint = history.last;
              expect(checkpoint['reason'], 'deadline');
              expect(checkpoint['taskWait']['taskIds'], [original]);
              expect(checkpoint['taskWait'], wait);
              expect(checkpoint['checkpoint']['next']['kind'], 'toolCalls');
              expect(checkpoint['checkpoint']['next']['calls'], [call]);
              final duringExpiry = history.where(
                (row) => (row['sequence'] as int) > pending,
              );
              expect(
                duringExpiry.map((row) => row['type']),
                isNot(
                  contains(
                    anyOf(
                      'toolStarted',
                      'toolFinished',
                      'taskDispatchRequested',
                    ),
                  ),
                ),
              );
              if (mode == 'legacy deadline') {
                history.last.remove('taskWait');
                installHistory(history);
              }
              await reopen();
            }
            final next = await resume(
              deadline: mode.endsWith('deadline')
                  ? DateTime.now().add(const Duration(minutes: 1))
                  : null,
            );
            if (mode == 'closed') await reopen();
            final reopened = engine.orchestrator!;
            await reopened.wait(owner, {
              'taskIds': [for (final t in reopened.tasks.records) t.id],
            }, Cancellation());
            expect(starts, 1);
            expect(reopened.tasks.records.single.id, original);
            expect(next.status, 'completed');
            if (mode.endsWith('deadline')) expect(modelRequests, 1);
            final result = (await session.read()).events.lastWhere(
              (r) => r['type'] == 'toolFinished',
            )['result'];
            if (mode == 'changed') {
              expect(result['reason'], 'taskResumeMismatch');
            } else {
              expect(result['taskId'], original);
            }
          },
        );
      for (final scenario in [
        'completed',
        'running',
        'conflict',
        'interrupted',
        'conflict interrupted',
        'hook',
        'hook conflict interrupted',
        'hook interrupted',
        'hook wait',
        'hook wait conflict',
        'legacy hook',
        'legacy hook wait conflict',
        'legacy hook wait conflict interrupted',
        'legacy hook wait conflict interrupted unrelated',
        'legacy conflict interrupted',
      ]) {
        test('reuse after cancelling a wait: $scenario', () async {
          final entered = Completer<void>(), release = Completer<void>();
          final child = _Client(
            block: () async {
              entered.complete();
              await release.future;
            },
          );
          var starts = 0;
          TaskEnvironment environment() =>
              env(() => starts++ == 0 ? child : _Client());
          Future<void> drain() async {
            final tasks = engine.orchestrator!;
            await tasks.wait(owner, {
              'taskIds': [for (final task in tasks.tasks.records) task.id],
            }, Cancellation());
          }

          final first = await session.submit(
            'one',
            'start',
            (_, _) async =>
                Reply.call('task_dispatch', {...reused, 'wait': true}),
            (_) async => true,
            taskEnvironment: (_, _, _) => environment(),
          );
          expect(first.status, 'paused');
          await entered.future;
          final original = engine.orchestrator!.tasks.records.single.id;
          if (scenario == 'running') await session.cancelPaused('stop');
          release.complete();
          await drain();
          expect(
            engine.orchestrator!.tasks.committed(original)!.state,
            TaskState.succeeded,
          );
          if (scenario != 'running') await session.cancelPaused('stop');
          final conflict = scenario.contains('conflict');
          final hook = scenario.contains('hook');
          final second = await session.submit(
            'two',
            'continue',
            (_, _) async => Reply.calls([
              RequestedTool('task_dispatch', other),
              RequestedTool('task_dispatch', {
                ...job(0),
                'wait': scenario.contains('wait'),
                if (!hook) 'idempotencyKey': 'reuse',
                if (conflict) 'prompt': 'different',
              }),
            ]),
            (_) async => true,
            taskEnvironment: (_, _, _) => environment(),
          );
          expect(second.status, 'paused');
          await drain();
          await reopen();
          final model = _Client();
          Future<TurnOutcome> resume(String id) => session.submit(
            id,
            '',
            null,
            (_) async => true,
            policy: scenario.startsWith('legacy hook wait conflict interrupted')
                ? PolicyOptions()
                : null,
            hooks: hook
                ? SessionHooks(
                    beforeToolCall: (event, _) {
                      final args = event['arguments'] as Json;
                      return args['title'] == reused['title']
                          ? HookDecision.modify({
                              ...args,
                              'idempotencyKey': 'reuse',
                            })
                          : const HookDecision.allow();
                    },
                  )
                : null,
            client: model,
            resume: true,
            outputReserve: 10,
            taskEnvironment: (_, _, _) => environment(),
          );
          await session.setBudget('low', 1, null, null);
          expect((await resume('again')).status, 'paused');
          expect(model.calls, 0);
          final rows = (await session.read()).events;
          final result = rows.lastWhere(
            (e) => e['type'] == 'toolFinished',
          )['result'];
          if (conflict) {
            expect(result['reason'], 'taskIdempotencyConflict');
          } else {
            expect(result['taskId'], original);
            expect(result['output'], 'done');
          }
          final observed = rows.lastWhere(
            (e) => e['type'] == 'taskTerminalObserved',
          );
          expect(observed['taskReceipt']['taskId'], original);
          expect(observed['taskReceipt'], isNot(contains('output')));
          expect(rows.where((e) => e['type'] == 'taskTreeBound'), isEmpty);
          final start = rows.lastIndexWhere(
            (e) =>
                e['type'] == 'toolStarted' ||
                e['type'] == 'taskDispatchRequested',
          );
          expect(rows.indexOf(observed), lessThan(start));
          expect(observed['toolCallId'], rows[start]['toolCallId']);
          final binding = observed['taskInvocation'];
          final receipt = observed['taskReceipt'];
          expect(binding['reuse'], !conflict);
          expect(binding['idempotencyKey'], receipt['idempotencyKey']);
          expect(
            binding['requestDigest'] == receipt['requestDigest'],
            !conflict,
          );
          if (scenario.startsWith('legacy hook wait conflict interrupted')) {
            final executed = rows.lastWhere(
              (r) =>
                  r['type'] == 'policyEvaluated' && r['phase'] == 'execution',
            );
            expect(executed['verdict'], 'allow');
            expect(executed['toolCallId'], observed['toolCallId']);
            expect(executed['arguments']['idempotencyKey'], 'reuse');
            if (scenario.endsWith('unrelated'))
              executed['toolCallId'] = 'other';
          }
          if (scenario.startsWith('legacy')) {
            // fe33f54 recorded only the original terminal receipt.
            for (final row in rows.where(
              (e) => e['type'] == 'taskTerminalObserved',
            )) {
              row.remove('toolCallId');
              row.remove('taskInvocation');
            }
            for (final row in rows.where(
              (e) => e['type'] == 'taskDispatchRequested',
            )) {
              row.remove('arguments');
            }
            installHistory(rows);
          }
          if (scenario.contains('interrupted')) {
            // Crash after announcing the reuse, before the result. Recovery
            // supplies an interrupted tool result with no task projection.
            installHistory(rows.take(start + 1).toList());
            await reopen();
            await session.recover();
            await session.setBudget('raise', 300, null, null);
            final next = session.submit(
              'final',
              'new',
              null,
              (_) async => true,
              client: model,
              outputReserve: 10,
              taskEnvironment: (_, _, _) => environment(),
            );
            if (scenario.endsWith('unrelated')) {
              await expectLater(next, throwsStateError);
              expect(model.calls, 0);
              expect(starts, 2);
              return;
            }
            expect((await next).status, 'completed');
          } else {
            if (scenario == 'completed' || scenario == 'hook') {
              for (final field in [
                'taskId',
                'state',
                'toolCallId',
                'reuse',
                'requestDigest',
                'arguments',
              ]) {
                final corrupt = (jsonDecode(jsonEncode(rows)) as List)
                    .cast<Json>();
                final proof = corrupt[rows.indexOf(observed)];
                switch (field) {
                  case 'taskId':
                    corrupt.lastWhere(
                      (e) => e['type'] == 'toolFinished',
                    )['result'][field] = 'wrong';
                  case 'state':
                    proof['taskReceipt'][field] = 'failed';
                  case 'toolCallId':
                    proof[field] = 'wrong';
                  case 'reuse':
                    proof['taskInvocation'][field] = false;
                  case 'requestDigest':
                    proof['taskInvocation'][field] = '0' * 64;
                    proof['taskInvocation']['reuse'] = false;
                  case 'arguments':
                    corrupt[start][field]['prompt'] = 'wrong';
                }
                installHistory(corrupt);
                await session.setBudget('raise', 300, null, null);
                await expectLater(
                  resume('final'),
                  throwsStateError,
                  reason: field,
                );
                expect(model.calls, 0);
                installHistory(rows);
              }
            }
            await reopen();
            await session.setBudget('raise', 300, null, null);
            expect((await resume('final')).status, 'completed');
          }
          expect(model.calls, 1);
          expect(starts, 2);
          expect(engine.orchestrator!.tasks.records, hasLength(2));
          expect(
            (await session.read()).events.where(
              (r) => r['type'] == 'budgetReserved',
            ),
            hasLength(1),
          );
        });
      }
      for (final legacy in [true, false])
        test(
          'branch inherits terminal observations without task ownership legacy=$legacy',
          () async {
            final source = await session.submit(
              'source',
              'start',
              (_, _) async =>
                  Reply.call('task_dispatch', {...reused, 'wait': true}),
              (_) async => true,
              taskEnvironment: (_, _, _) => env(() => _Client()),
            );
            expect(source.status, 'paused');
            final tasks = engine.orchestrator!;
            final id = tasks.tasks.records.single.id;
            await tasks.wait(owner, {
              'taskIds': [id],
            }, Cancellation());
            await session.setBudget('low', 1, null, null);
            final capped = await session.submit(
              'switch',
              '',
              null,
              (_) async => true,
              client: _Client(),
              outputReserve: 10,
              resume: true,
              taskEnvironment: (_, _, _) => env(() => _Client()),
            );
            expect(capped.status, 'paused');
            expect(
              (await session.read()).events.where(
                (e) => e['type'] == 'taskTerminalObserved',
              ),
              hasLength(1),
            );
            await session.cancelPaused('cancel');
            await session.setBudget('raise', 300, null, null);
            await session.submit(
              'cut',
              'message',
              (_, _) async => Reply.answer('answer'),
              (_) async => true,
            );
            final sequence =
                (await session.read()).events.lastWhere(
                      (e) => e['type'] == 'modelResponded',
                    )['sequence']
                    as int;
            final files = SessionStore(path.parent);
            final sessions = Sessions(db);
            if (legacy) {
              final old = (await session.read()).events;
              final observation = old.singleWhere(
                (r) => r['type'] == 'taskTerminalObserved',
              );
              observation.remove('taskInvocation');
              observation.remove('toolCallId');
              installHistory(old);
            }
            Future<DurableSession> fork(String from, int cut) async {
              final copy = stored
                  ? DurableSession.stored(
                      sessions.session(await sessions.branch(from, cut)),
                      engine: engine,
                    )
                  : DurableSession(
                      files.branch(work, from, cut),
                      store: files,
                      engine: engine,
                    );
              addTearDown(copy.close);
              return copy;
            }

            Future<int> charges(DurableSession copy) async =>
                Orchestrator.sessionUsage(
                  stored ? null : tasks.tasks.directory,
                  (await copy.read()).events,
                  budgets: stored ? tasks.tasks.budgets : null,
                ).tokens;
            Future<TurnOutcome> query(DurableSession copy, _Client model) =>
                copy.submit(
                  newId(),
                  'question',
                  null,
                  (_) async => true,
                  client: model,
                  outputReserve: 10,
                );
            final branch = await fork(owner, sequence);
            final inherited = (await branch.read()).events;
            final local = inherited.first['sessionId'] as String;
            final model = _Client();
            for (final field in [
              'sourceSessionId',
              'sourceSequence',
              'sessionId',
            ]) {
              final bad = (jsonDecode(jsonEncode(inherited)) as List)
                  .cast<Json>();
              if (field == 'sessionId') {
                bad.singleWhere(
                  (r) => r['type'] == 'taskTerminalObserved',
                )['taskReceipt'][field] = local;
              } else {
                bad.last[field] = field == 'sourceSequence'
                    ? sequence + 1
                    : '0' * 32;
              }
              installHistory(bad, stored ? null : branch.directory);
              await expectLater(
                query(branch, model),
                field == 'sourceSequence'
                    ? throwsFormatException
                    : throwsStateError,
              );
              expect(model.calls, 0);
              installHistory(inherited, stored ? null : branch.directory);
            }
            expect((await query(branch, model)).status, 'completed');
            expect(await charges(branch), 20);
            // Reusing the key here must start a local task, never authorize
            // the branch to read or reuse the original owner's result.
            final child = await branch.submit(
              'local',
              'same key',
              null,
              (_) async => true,
              client: _Client(jobs: 1, dispatch: reused),
              outputReserve: 10,
              taskEnvironment: (_, _, _) => env(() => _Client()),
            );
            expect(child.status, 'completed');
            final localTask = tasks.tasks.records.singleWhere(
              (t) => t.id != id,
            );
            await tasks.wait(local, {
              'taskIds': [localTask.id],
            }, Cancellation());
            expect(localTask.toJson()['sessionId'], local);
            expect(await charges(session), 0);
            expect(await charges(branch), 80);
            final last =
                (await branch.read()).events.lastWhere(
                      (r) => r['type'] == 'modelResponded',
                    )['sequence']
                    as int;
            // Either retain the original marker, or cut before it. Both
            // paths keep the original receipt while charges follow the cut.
            final user =
                (await branch.read()).events.lastWhere(
                      (e) => e['type'] == 'runStarted',
                    )['sequence']
                    as int;
            for (final cut in [sequence, last, user]) {
              final descendant = await fork(local, cut);
              final rows = (await descendant.read()).events;
              expect(rows.last['sourceSessionId'], local);
              if (cut == sequence)
                expect(rows.last['inheritedSessionId'], owner);
              final prior = cut == sequence
                  ? 0
                  : cut == user
                  ? 20
                  : 80;
              if (cut == user)
                await descendant.setBudget('short', 80, null, null);
              expect(await charges(descendant), prior);
              expect((await query(descendant, _Client())).status, 'completed');
              expect(await charges(descendant), prior + 20);
            }
            expect(tasks.tasks.records, hasLength(2));
          },
        );
      test(
        'all intra-turn branch points charge only retained admissions',
        () async {
          await session.setBudget('cap', 500, 500, prices);
          final tasks = engine.orchestrator!;
          var children = 0;
          final outcome = await session.submit(
            'multi',
            'begin',
            null,
            (_) async => true,
            client: _CutClient(),
            outputReserve: 10,
            prices: prices,
            taskEnvironment: (_, _, _) => env(() => _Client()),
            hooks: SessionHooks(
              afterToolCall: (e, _) async {
                await tasks.wait(owner, {
                  'taskIds': [e['result']['taskId']],
                }, Cancellation());
                if (++children == 1) await session.steerAsync('between');
              },
            ),
          );
          expect(outcome.status, 'completed');
          expect(children, 2);
          final files = SessionStore(path.parent);
          final sessions = Sessions(db);
          final rows = (await session.read()).events;
          final cuts = rows
              .where(
                (e) => const [
                  'runStarted',
                  'modelResponded',
                  'inputApplied',
                ].contains(e['type']),
              )
              .toList();
          expect(cuts, hasLength(5));
          final run = outcome.turnId;
          final tree = stored
              ? tasks.tasks.budgets[run]!
              : File(
                  '${tasks.tasks.directory.path}/budgets/$run.jsonl',
                ).readAsLinesSync().map((line) => jsonDecode(line) as Json);
          final legacy = [
            for (final row in tree) {...row}..remove('originScope'),
          ];
          for (final (i, cut) in cuts.indexed) {
            final sequence = cut['sequence'] as int;
            final copy = stored
                ? DurableSession.stored(
                    sessions.session(await sessions.branch(owner, sequence)),
                    engine: engine,
                  )
                : DurableSession(
                    files.branch(work, owner, sequence),
                    store: files,
                    engine: engine,
                  );
            addTearDown(copy.close);
            Future<({int tokens, int costMicros})> usage() async =>
                Orchestrator.sessionUsage(
                  stored ? null : tasks.tasks.directory,
                  (await copy.read()).events,
                  budgets: stored ? tasks.tasks.budgets : null,
                );
            final used = [0, 20, 40, 60, 100][i];
            // No child is visible at the first two cuts. Once a legacy
            // child is visible, retain any costs with no provable origin.
            final old = Orchestrator.sessionUsage(
              null,
              (await copy.read()).events,
              budgets: {run: legacy},
            );
            final conservative = i < 2 ? used : 100;
            expect(old, (tokens: conservative, costMicros: conservative));
            expect(await usage(), (
              tokens: used,
              costMicros: used,
            ), reason: 'cut $sequence');
            await copy.setBudget('bound', used + 50, used + 50, prices);
            final q = await copy.submit(
              'query',
              'continue',
              null,
              (_) async => true,
              client: _Client(),
              outputReserve: 10,
              prices: prices,
            );
            expect(q.status, 'completed', reason: 'cut $sequence');
            expect(await usage(), (tokens: used + 20, costMicros: used + 20));
          }
          expect(tasks.tasks.records, hasLength(2));
        },
      );
      test('metered receipt reused across turns and a client change', () async {
        await session.setBudget('initial', 300, 300, prices);
        final parent = _Client(jobs: 1, dispatch: reused);
        var starts = 0;
        TaskEnvironment environment() => env(() {
          starts++;
          return _Client();
        });
        Future<void> drain() async {
          final tasks = engine.orchestrator!;
          await tasks.wait(owner, {
            'taskIds': [for (final task in tasks.tasks.records) task.id],
          }, Cancellation());
        }

        Future<({int tokens, int costMicros})> used() async {
          final tasks = engine.orchestrator!.tasks;
          return Orchestrator.sessionUsage(
            stored ? null : tasks.directory,
            (await session.read()).events,
            budgets: stored ? tasks.budgets : null,
          );
        }

        final first = await session.submit(
          'first',
          'start',
          null,
          (_) async => true,
          client: parent,
          prices: prices,
          outputReserve: 10,
          taskEnvironment: (_, _, _) => environment(),
        );
        expect(first.status, 'completed');
        await drain();
        expect(await used(), (tokens: 60, costMicros: 60));
        final second = await session.submit(
          'second',
          'continue',
          (_, _) async => Reply.calls([
            RequestedTool('task_dispatch', other),
            RequestedTool('task_dispatch', reused),
          ]),
          (_) async => true,
          taskEnvironment: (_, _, _) => environment(),
        );
        expect(second.status, 'paused');
        await drain();
        final ids = engine.orchestrator!.tasks.records.map((r) => r.id).toSet();
        expect(ids, hasLength(2));
        await reopen();
        final model = _Client();
        Future<TurnOutcome> resume(String key) => session.submit(
          key,
          '',
          null,
          (_) async => true,
          client: model,
          prices: prices,
          outputReserve: 10,
          resume: true,
          taskEnvironment: (_, _, _) => environment(),
        );
        await session.setBudget('cap', 61, 61, prices);
        expect((await resume('again')).status, 'paused');
        expect(model.calls, 0);
        expect(await used(), (tokens: 60, costMicros: 60));
        await reopen();
        await session.setBudget('raise', 300, 300, prices);
        Future<void> refused() async {
          await expectLater(
            resume('last'),
            throwsA(
              isA<StateError>().having(
                (e) => e.message,
                'message',
                'Missing task reservations',
              ),
            ),
          );
          expect(model.calls, 0);
        }

        // A receipt copied from another scope or request cannot exempt
        // the later turn from the requirement for its own budget tree.
        final key = (collection: 'sessions', id: owner);
        final journal = File('${path.path}/events.jsonl');
        final original = stored
            ? await db.read(key)
            : JournalData((await session.read()).events);
        void install(JournalData data) {
          if (stored) {
            db.data[key] = data;
          } else {
            journal.writeAsStringSync(
              data.rows.map((r) => '${jsonEncode(r)}\n').join(),
            );
          }
        }

        for (final field in [
          'sessionId',
          'parentTaskId',
          'rootRunId',
          'runId',
          'idempotencyKey',
          'requestDigest',
        ]) {
          final rows = (jsonDecode(jsonEncode(original.rows)) as List)
              .cast<Json>();
          final receipt = rows.firstWhere(
            (e) => e['type'] == 'toolFinished' && e['name'] == 'task_dispatch',
          );
          receipt['result'][field] = 'unrelated';
          install(JournalData(rows, blobs: original.blobs));
          try {
            await refused();
          } finally {
            install(original);
          }
        }

        // A valid replay must not forgive the *original* tree's charges.
        if (stored) {
          final ledger = ledgerStore.data.keys.single;
          final data = ledgerStore.data[ledger]!;
          ledgerStore.data[ledger] = JournalData([
            for (final row in data.rows)
              if (row['budgetRun'] != first.turnId) row,
          ], blobs: data.blobs);
          try {
            await reopen();
            await refused();
          } finally {
            ledgerStore.data[ledger] = data;
            await reopen();
          }
        } else {
          final budgets = engine.orchestrator!.tasks.directory;
          final file = File('${budgets.path}/budgets/${first.turnId}.jsonl');
          final bytes = file.readAsBytesSync();
          file.deleteSync();
          try {
            await refused();
          } finally {
            file.writeAsBytesSync(bytes);
          }
        }
        expect((await resume('last')).status, 'completed');
        expect(model.calls, 1);
        expect(await used(), (tokens: 80, costMicros: 80));
        expect(starts, 2);
        expect(
          engine.orchestrator!.tasks.records.map((r) => r.id).toSet(),
          ids,
        );
      });
      for (final group in [
        [waiting],
        [
          {...waiting, 'idempotencyKey': 'reuse'},
          {...waiting, 'idempotencyKey': 'reuse'},
        ],
        [reused, other, reused],
      ])
        test(
          'unmetered checkpoint replay before first metered reservation calls=${group.length}',
          () async {
            final r = await session.submit(
              'one',
              'go',
              (h, _) async => Reply.calls([
                for (final args in group) RequestedTool('task_dispatch', args),
              ]),
              (_) async => true,
              taskEnvironment: (_, _, _) => env(() => _Client()),
            );
            expect(r.status, 'paused');
            final tasks = engine.orchestrator!;
            await tasks.wait(owner, {
              'taskIds': [for (final task in tasks.tasks.records) task.id],
            }, Cancellation());
            await reopen();
            final model = _Client();
            Future<TurnOutcome> resume(String key) => session.submit(
              key,
              '',
              null,
              (_) async => true,
              client: model,
              outputReserve: 10,
              resume: true,
              taskEnvironment: (_, _, _) => env(() => _Client()),
            );
            await session.setBudget('cap', 1, null, null);
            expect((await resume('again')).status, 'paused');
            expect(model.calls, 0);
            await session.setBudget('raise', 300, null, null);
            if (stored && group.length == 3) {
              // Only an authentic root receipt proves that the original
              // non-waiting task was admitted without a metered ledger.
              final key = (collection: 'sessions', id: owner);
              final original = db.data[key]!;
              for (final field in [
                'sessionId',
                'idempotencyKey',
                'requestDigest',
              ]) {
                final changed = await db.read(key);
                final first = changed.rows.firstWhere(
                  (r) =>
                      r['type'] == 'toolFinished' &&
                      r['name'] == 'task_dispatch',
                );
                first['result'][field] = 'unrelated';
                db.data[key] = changed;
                try {
                  await expectLater(
                    resume('last'),
                    throwsA(
                      isA<StateError>().having(
                        (e) => e.message,
                        'message',
                        'Missing task reservations',
                      ),
                    ),
                  );
                  expect(model.calls, 0);
                } finally {
                  db.data[key] = original;
                }
              }
            }
            expect((await resume('last')).status, 'completed');
            expect(
              engine.orchestrator!.tasks.records,
              hasLength(group.length == 3 ? 2 : 1),
            );
            expect(model.calls, 1);
          },
        );
      test('committed actual frees the tool and next request', () async {
        await session.setBudget('cap', 100, null, null);
        final model = _Client(count: 90, echo: true);
        var calls = 0;
        final result = await session.submit(
          'one',
          'go',
          null,
          (_) async => true,
          client: model,
          outputReserve: 10,
          strictLimits: true,
          tools: {
            'echo': Tool((_) {
              calls++;
              return {'ok': true};
            }),
          },
        );
        expect(result.status, 'completed');
        expect(calls, 1);
        expect(model.calls, 2);
      });
      test('committed overrun prevents completed answer', () async {
        await session.setBudget('cap', null, 100, prices);
        final r = await session.submit(
          'one',
          'go',
          null,
          (_) async => true,
          client: _Client(actual: 110),
          prices: prices,
          outputReserve: 10,
          strictLimits: true,
        );
        expect(r.status, 'incomplete');
        expect(
          (await session.read()).finishes[r.turnId]!['limit'],
          'costBudget',
        );
      });
      for (final legacy in [false, true]) {
        test(
          'unmetered callback history supports later cap legacy=$legacy',
          () async {
            final r = await session.submit(
              'one',
              'go',
              (h, _) async => h.last['role'] == 'tool'
                  ? Reply.answer('ok')
                  : Reply.call('task_dispatch', job(0)),
              (_) async => true,
              taskEnvironment: (_, _, _) => env(() => _Client()),
            );
            expect(r.status, 'completed');
            final tasks = engine.orchestrator!;
            await tasks.wait(owner, {
              'taskIds': [tasks.tasks.records.single.id],
            }, Cancellation());
            if (legacy) {
              final rows = (await session.read()).events;
              for (final e in rows) {
                e.remove('taskMetered');
              }
              if (stored) {
                db.data[(collection: 'sessions', id: owner)] = JournalData(
                  rows,
                );
              } else {
                File('${path.path}/events.jsonl').writeAsStringSync(
                  '${rows.map(jsonEncode).join("\n")}\n',
                  flush: true,
                );
              }
            } else {
              expect(
                (await session.read()).starts[r.turnId]!['taskMetered'],
                false,
              );
            }
            await session.setBudget('cap', 300, null, null);
            final next = await session.submit(
              'two',
              'again',
              null,
              (_) async => true,
              client: _Client(),
              outputReserve: 10,
            );
            expect(next.status, 'completed');
          },
        );
      }
      test(
        'parallel detached admissions share the short session lease',
        () async {
          await session.setBudget('cap', 5000, 5000, prices);
          final entered = Completer<void>(), release = Completer<void>();
          var paused = 0, calls = 0;
          final r = await session.submit(
            'one',
            'go',
            null,
            (_) async => true,
            client: _Client(jobs: 3),
            prices: prices,
            outputReserve: 10,
            taskEnvironment: (_, _, _) => env(
              () => _Client(
                onStart: () => calls++,
                block: () async {
                  if (++paused == 3) entered.complete();
                  await release.future;
                },
              ),
            ),
          );
          expect(r.status, 'completed');
          await entered.future.timeout(const Duration(seconds: 3));
          final tasks = engine.orchestrator!;
          final ids = tasks.tasks.records.map((t) => t.id).toList();
          release.complete();
          await tasks
              .wait(owner, {'taskIds': ids, 'mode': 'all'}, Cancellation())
              .timeout(const Duration(seconds: 4));
          for (final id in ids) {
            expect(tasks.statusFor(owner, id)['state'], 'succeeded');
          }
          expect(calls, 6);
        },
      );
    });
  }
}
