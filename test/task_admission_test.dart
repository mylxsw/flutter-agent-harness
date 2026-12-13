import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/harness.dart';
import 'package:flutter_agent_harness/model.dart' show TokenCounter, ModelError;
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
    this.block,
    this.onStart,
    this.echo = false,
  });
  final int count, actual, jobs;
  final bool echo;
  final Future<void> Function()? block;
  final void Function()? onStart;
  int calls = 0;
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
    calls++;
    onStart?.call();
    yield UsageReported({'inputTokens': actual - 10, 'outputTokens': 10});
    if (calls == 1 && jobs > 0) {
      for (int i = 0; i < jobs; i++) {
        yield CallFragment(
          i,
          jsonEncode(job(i)),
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
      test(
        'unmetered checkpoint replay before first metered reservation',
        () async {
          final r = await session.submit(
            'one',
            'go',
            (h, _) async =>
                Reply.call('task_dispatch', {...job(0), 'wait': true}),
            (_) async => true,
            taskEnvironment: (_, _, _) => env(() => _Client()),
          );
          expect(r.status, 'paused');
          final tasks = engine.orchestrator!;
          await tasks.wait(owner, {
            'taskIds': [tasks.tasks.records.single.id],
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
          expect((await resume('last')).status, 'completed');
          expect(engine.orchestrator!.tasks.records, hasLength(1));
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
