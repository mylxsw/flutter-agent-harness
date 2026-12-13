import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/harness.dart';
import 'package:flutter_agent_harness/model.dart' show TokenCounter;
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

void main() {
  for (final stored in [true, false]) {
    late Directory root, work;
    late DurableSession session;
    late HarnessEngine engine;
    late String owner;
    late ExampleStore db;
    late Directory path;
    group('admission stored=$stored', () {
      setUp(() async {
        root = Directory.systemTemp.createTempSync('admission-');
        work = Directory('${root.path}/work')..createSync();
        final files = SessionStore(Directory('${root.path}/sessions'));
        db = ExampleStore();
        final sessions = Sessions(db);
        engine = stored
            ? await HarnessEngine.stored(ExampleStore(), namespace: 'tasks')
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
