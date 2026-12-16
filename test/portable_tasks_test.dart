import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/harness.dart';
import 'package:flutter_agent_harness/providers/gemini.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleStore;

const args = <String, dynamic>{
  'target': 'subagent:reviewer',
  'title': 'example',
  'prompt': 'nested',
  'workspaceMode': 'inherit_readonly',
  'wait': true,
};
final request = TaskRequest({
  ...args,
  'prompt': 'private root prompt',
}, defaultKey: 'job');
void main() {
  late String owner, run;
  late ExampleStore db;
  late List<Json> wire;
  late Completer<void> entered, release;
  late int calls;
  setUp(() {
    owner = newId();
    run = newId();
    db = ExampleStore();
    wire = [];
    calls = 0;
    entered = Completer<void>();
    release = Completer<void>();
  });
  final parts = [
    {'text': 'notice'},
    {
      'thoughtSignature': 'opaque-signature',
      'functionCall': {'name': 'task_dispatch', 'args': args},
    },
  ];
  ModelClient model() => GeminiClient(
    'fixture',
    '',
    (path, headers, body, stream, cancel) async* {
      wire.add(body);
      final nested = body['contents'].first['parts'].first['text'] == 'nested';
      if (nested) {
        entered.complete();
        await release.future;
      }
      yield {
        'candidates': [
          {
            'content': {
              'parts': (nested || calls++ > 0)
                  ? [
                      {'text': nested ? 'nested answer' : 'done'},
                    ]
                  : parts,
            },
            'finishReason': 'STOP',
          },
        ],
      };
    },
    false,
    128,
  );
  TaskScope scope({String workspace = '', bool redact = false}) => TaskScope(
    sessionId: owner,
    runId: run,
    budget: TreeBudget(),
    environment: TaskEnvironment(
      workspace: workspace,
      model: model,
      permissionMode: 'default',
      tools: taskToolNames,
      redact: (value) =>
          redact ? value.replaceAll('opaque-signature', 'masked') : value,
    ),
  );
  Future<void> settle(Orchestrator runtime, TaskRecord task) async {
    await runtime
        .wait(owner, {
          'taskIds': [task.id],
        }, Cancellation())
        .timeout(const Duration(seconds: 4));
    expect(
      runtime.statusFor(owner, task.id)['state'],
      'succeeded',
      reason: runtime.statusFor(owner, task.id).toString(),
    );
  }

  for (final mode in ['file', 'host', 'redacted']) {
    test('nested task wait preserves signed wire parts $mode', () async {
      final dir = mode == 'file' ? Directory.systemTemp.createTempSync() : null;
      if (dir != null) addTearDown(() => dir.deleteSync(recursive: true));
      final engine = dir == null
          ? await HarnessEngine.stored(db, namespace: 'app')
          : HarnessEngine(taskDirectory: dir);
      addTearDown(engine.close);
      final runtime = engine.orchestrator!;
      final root = scope(
        workspace: dir?.resolveSymbolicLinksSync() ?? '',
        redact: mode == 'redacted',
      );
      final task = await runtime.dispatchAsync(root, request);
      await entered.future.timeout(const Duration(seconds: 4));
      release.complete();
      await settle(runtime, task);
      expect(wire, hasLength(3));
      final actual = wire.last['contents'][1]['parts'];
      if (mode != 'redacted') expect(actual, parts);
      if (dir == null) {
        final data = db.data.values.single;
        expect(jsonEncode(data.rows), isNot(contains('opaque-signature')));
        expect(jsonEncode(data.rows), isNot(contains('private root prompt')));
        expect(
          data.rows.where(
            (e) => e['type'] == 'runPaused' && e['childTask'] == task.id,
          ),
          isNotEmpty,
        );
        if (mode == 'redacted')
          expect(
            data.blobs.values.map(utf8.decode).join(),
            isNot(contains('opaque-signature')),
          );
        await engine.close();
        final restored = await HarnessEngine.stored(db, namespace: 'app');
        addTearDown(restored.close);
        expect(
          (await restored.orchestrator!.dispatchAsync(root, request)).id,
          task.id,
        );
        expect(restored.orchestrator!.list(root), hasLength(2));
        expect(wire, hasLength(3));
      }
    });
  }
  test(
    'a reopened committed task wait reuses the nested result and signature',
    () async {
      final engine = await HarnessEngine.stored(db, namespace: 'app');
      final root = scope();
      final task = await engine.orchestrator!.dispatchAsync(root, request);
      await entered.future.timeout(const Duration(seconds: 4));
      release.complete();
      await settle(engine.orchestrator!, task);
      await engine.close();
      final key = db.data.keys.single;
      final data = db.data[key]!;
      final stop = data.rows.indexWhere(
        (e) => e['type'] == 'runResumed' && e['childTask'] == task.id,
      );
      expect(stop, isPositive);
      db.data[key] = JournalData(
        data.rows.take(stop).toList(),
        blobs: data.blobs,
      );
      final restored = await HarnessEngine.stored(db, namespace: 'app');
      addTearDown(restored.close);
      final runtime = restored.orchestrator!;
      final restarted = await runtime.dispatchAsync(scope(), request);
      expect(restarted.id, task.id);
      await settle(runtime, restarted);
      expect(wire, hasLength(4));
      expect(wire.last['contents'], wire[2]['contents']);
      expect(runtime.list(root), hasLength(2));
    },
  );
  test(
    'journal failure before model has no provider request and releases lease',
    () async {
      final engine = await HarnessEngine.stored(db, namespace: 'app');
      db.beforeCommit = (batch) async {
        if (batch.rows.any((e) => e['type'] == 'modelRequested'))
          throw StateError('failed');
      };
      final runtime = engine.orchestrator!;
      await expectLater(() async {
        final task = await runtime.dispatchAsync(scope(), request);
        await runtime.wait(owner, {
          'taskIds': [task.id],
        }, Cancellation());
      }(), throwsA(isA<HostFailure>()));
      await expectLater(engine.close(), throwsA(isA<HostFailure>()));
      expect(wire, isEmpty);
      expect(db.owners, isEmpty);
    },
  );
  test('competing tasks stay invisible until admission commits', () async {
    final engine = await HarnessEngine.stored(db, namespace: 'app');
    addTearDown(engine.close);
    final runtime = engine.orchestrator!, root = scope();
    await expectLater(
      HarnessEngine.stored(db, namespace: 'app'),
      throwsA(isA<SessionBusy>()),
    );
    final blocked = Completer<void>(), go = Completer<void>();
    db.beforeCommit = (batch) async {
      if (!blocked.isCompleted &&
          batch.rows.any((e) => e['state'] == 'queued')) {
        blocked.complete();
        await go.future;
      }
    };
    final first = runtime.dispatchAsync(root, request);
    await blocked.future;
    final duplicate = runtime.dispatchAsync(root, request);
    expect(runtime.list(root), isEmpty);
    expect(wire, isEmpty);
    go.complete();
    final task = await first;
    expect((await duplicate).id, task.id);
    await entered.future;
    release.complete();
    await settle(runtime, task);
    expect(wire, hasLength(3));
  });

  for (final file in [false, true]) {
    test(
      'failed settlement cannot leak a completed session file=$file',
      () async {
        final ledger = ExampleStore();
        final engine = await HarnessEngine.stored(
          ledger,
          namespace: 'settlement',
        );
        final sessions = Sessions(db);
        final dir = file ? Directory.systemTemp.createTempSync() : null;
        if (dir != null) addTearDown(() => dir.deleteSync(recursive: true));
        final store = dir == null
            ? null
            : SessionStore(Directory('${dir.path}/store'));
        final target = store == null
            ? DurableSession.stored(
                sessions.session(await sessions.create()),
                engine: engine,
              )
            : DurableSession(
                store.create(Directory('${dir!.path}/work')..createSync()),
                store: store,
                engine: engine,
              );
        addTearDown(target.close);
        ledger.beforeCommit = (batch) async {
          if (batch.rows.any((e) => e['type'] == 'budgetSettled'))
            throw StateError('lost settlement');
        };
        final events = <String>[];
        calls = 1;
        await expectLater(
          target.submit(
            newId(),
            'go',
            null,
            (_) async => true,
            client: model(),
            outputReserve: 128,
            tokenBudget: 100000,
            onEvent: (e) => events.add(e['type']),
            taskEnvironment: (_, _, _) => TaskEnvironment(
              model: model,
              permissionMode: 'default',
              tools: {},
            ),
          ),
          throwsA(isA<HostFailure>()),
        );
        expect(events, isNot(contains('runFinished')));
        expect((await target.read()).finishes, isEmpty);
        expect(wire, hasLength(1));
        await expectLater(engine.close(), throwsA(isA<HostFailure>()));
        expect(ledger.owners, isEmpty);
      },
    );
  }

  test(
    'nested escaped secrets never reach a decoded continuation blob',
    () async {
      const secret = 'private\n"quoted"';
      final engine = await HarnessEngine.stored(db, namespace: 'app');
      addTearDown(engine.close);
      final runtime = engine.orchestrator!;
      final root = TaskScope(
        sessionId: owner,
        runId: run,
        budget: TreeBudget(),
        environment: TaskEnvironment(
          permissionMode: 'default',
          tools: taskToolNames,
          redact: (s) => s.replaceAll(secret, 'masked'),
          model: () => GeminiClient(
            'fixture',
            '',
            (_, _, body, _, _) async* {
              final prompt = body['contents'].first['parts'].first['text'];
              final first =
                  prompt == request.prompt && body['contents'].length == 1;
              yield {
                'candidates': [
                  {
                    'content': {
                      'parts': first
                          ? [
                              {
                                'thoughtSignature': 'must-drop',
                                'functionCall': {
                                  'name': 'task_dispatch',
                                  'args': {...args, 'prompt': secret},
                                },
                              },
                            ]
                          : [
                              {'text': 'done'},
                            ],
                    },
                    'finishReason': 'STOP',
                  },
                ],
              };
            },
            false,
            128,
          ),
        ),
      );
      await settle(runtime, await runtime.dispatchAsync(root, request));
      expect(runtime.list(root), hasLength(2));
      for (final blob in db.data.values.single.blobs.values) {
        final decoded = jsonDecode(utf8.decode(blob)).toString();
        expect(decoded, isNot(contains(secret)));
        expect(decoded, isNot(contains('must-drop')));
      }
    },
  );

  for (final mode in [
    'complete',
    'cancel',
    'immediate',
    'malformed',
    'sameKey',
    'named',
  ]) {
    final cancel = mode == 'cancel' || mode == 'immediate';
    final malformed = mode == 'malformed' || mode == 'sameKey';
    final named = mode == 'named';
    test('three-level committed wait reattaches its children $mode', () async {
      final sent = <String>[];
      final routes = <(String, String)>[];
      final job = named
          ? TaskRequest({
              ...args,
              'target': 'subagent:coordinator',
              'prompt': request.prompt,
            }, defaultKey: 'job')
          : request;
      final resuming = Completer<void>();
      var reopened = false;
      final parked = Completer<void>();
      db.beforeCommit = (batch) async {
        if (malformed &&
            !parked.isCompleted &&
            batch.rows.any(
              (r) =>
                  r['type'] == 'runPaused' &&
                  r['childTask'] != null &&
                  db.data.values.single.rows.any(
                    (e) =>
                        e['task']?['taskId'] == r['childTask'] &&
                        e['task']['parentTaskId'] == null,
                  ),
            ))
          parked.complete();
      };
      ModelClient client(String model) => GeminiClient(
        model,
        '',
        (_, _, body, _, token) async* {
          final prompt =
              body['contents'].first['parts'].first['text'] as String;
          if (named) {
            final declarations =
                body['tools'].single['functionDeclarations'] as List;
            expect(declarations.map((tool) => tool['name']).toSet(), {
              'task_dispatch',
              if (prompt == request.prompt) 'task_wait',
            });
          }
          sent.add(prompt);
          routes.add((model, prompt));
          final next = prompt == request.prompt
              ? 'B'
              : prompt == 'B'
              ? 'C'
              : null;
          if (reopened && cancel && prompt == 'B') {
            resuming.complete();
            await token.signal;
            return;
          }
          if (malformed && prompt == 'C') await parked.future;
          final first = next != null && body['contents'].length == 1;
          final waiting =
              malformed &&
              prompt == request.prompt &&
              body['contents'].length == 3;
          yield {
            'candidates': [
              {
                'content': {
                  'parts': first
                      ? [
                          {
                            'thoughtSignature': 'signature-$prompt',
                            'functionCall': {
                              'name': 'task_dispatch',
                              'args': {
                                ...args,
                                if (named)
                                  'target': prompt == request.prompt
                                      ? 'subagent:observer'
                                      : 'subagent:reviewer',
                                'prompt': next,
                                if (mode == 'sameKey')
                                  'idempotencyKey': 'stable',
                                if (malformed && prompt == request.prompt)
                                  'wait': false,
                              },
                            },
                          },
                        ]
                      : waiting
                      ? [
                          {
                            'functionCall': {
                              'name': 'task_wait',
                              'args': {
                                'taskIds': [
                                  body['contents']
                                      .last['parts']
                                      .first['functionResponse']['response']['taskId'],
                                ],
                              },
                            },
                          },
                          {
                            'functionCall': {
                              'name': 'task_dispatch',
                              'args': <String, dynamic>{
                                if (mode == 'sameKey')
                                  'idempotencyKey': 'stable',
                              },
                            },
                          },
                        ]
                      : [
                          {'text': 'done'},
                        ],
                },
                'finishReason': 'STOP',
              },
            ],
          };
        },
        false,
        128,
      );
      TaskScope tree({
        String coordinator = 'first',
        bool register = true,
        bool revokeNestedDispatch = false,
      }) => TaskScope(
        sessionId: owner,
        runId: run,
        budget: TreeBudget(maxDepth: 3),
        environment: TaskEnvironment(
          permissionMode: 'default',
          tools: taskToolNames,
          model: () => client('fixture'),
          roles: [
            if (named && register)
              for (final (role, model) in [
                ('coordinator', coordinator),
                ('observer', 'second'),
              ])
                TaskRole(
                  name: role,
                  model: model,
                  instructions: 'Check the fixture.',
                  tools: [
                    if (role == 'coordinator' || !revokeNestedDispatch)
                      'task_dispatch',
                    if (role == 'coordinator') 'task_wait' else 'task_list',
                  ],
                  createClient: (id, instructions, thinking) =>
                      (client(id) as GeminiClient)..instructions = instructions,
                ),
          ],
        ),
      );
      Future<Orchestrator> open() => Orchestrator.open(
        db,
        namespace: 'tree',
        approvals: ApprovalCoordinator(),
        maxDepth: 3,
      );
      final initial = await open();
      final root = tree();
      if (named) {
        await expectLater(
          initial.dispatchAsync(tree(register: false), job),
          throwsA(
            isA<ToolFailure>().having(
              (e) => e.reason,
              'reason',
              'unknownTaskRole',
            ),
          ),
        );
        expect(initial.list(root), isEmpty);
      }
      final task = await initial.dispatchAsync(root, job);
      await settle(initial, task);
      final child = initial
          .list(root)
          .singleWhere((e) => e['parentTaskId'] == task.id)['taskId'];
      await initial.close();
      final key = db.data.keys.single;
      final data = db.data[key]!;
      final stop = data.rows.indexWhere(
        (e) => e['type'] == 'runResumed' && e['childTask'] == child,
      );
      expect(stop, isPositive);
      db.data[key] = JournalData(
        data.rows.take(stop).toList(),
        blobs: data.blobs,
      );
      reopened = true;
      final runtime = await open();
      addTearDown(runtime.close);
      final again = tree();
      if (named) {
        final before = routes.length;
        for (final changed in [
          tree(coordinator: 'replacement'),
          tree(register: false),
          tree(revokeNestedDispatch: true),
        ]) {
          await expectLater(
            runtime.dispatchAsync(changed, job),
            throwsA(
              isA<ToolFailure>().having(
                (e) => e.reason,
                'reason',
                'taskRoleChanged',
              ),
            ),
          );
        }
        expect(routes, hasLength(before));
      }
      final dispatch = runtime.dispatchAsync(again, job);
      if (mode == 'immediate') await runtime.cancel(owner, task.id);
      final resumed = await dispatch;
      if (cancel) {
        if (mode != 'immediate') {
          await resuming.future.timeout(const Duration(seconds: 4));
          await runtime.cancel(owner, resumed.id);
        }
        expect(runtime.statusFor(owner, child)['state'], 'cancelled');
        expect(runtime.statusFor(owner, resumed.id)['state'], 'cancelled');
      } else {
        await settle(runtime, resumed);
        expect(sent.skip(malformed ? 6 : 5), ['B', request.prompt]);
      }
      expect(sent.where((p) => p == 'C'), hasLength(1));
      if (named) {
        expect(routes, [
          ('first', request.prompt),
          ('second', 'B'),
          ('fixture', 'C'),
          ('second', 'B'),
          ('first', request.prompt),
          ('second', 'B'),
          ('first', request.prompt),
        ]);
        expect(
          (await runtime.dispatchAsync(tree(register: false), job)).id,
          task.id,
        );
        expect(routes, hasLength(7));
      }
      if (mode == 'immediate') {
        await runtime.close();
        final check = await open();
        expect(check.statusFor(owner, child)['state'], 'cancelled');
        await check.close();
      }
      expect(runtime.list(again), hasLength(3));
      expect(
        db.data[key]!.rows.where((e) => e['state'] == 'queued'),
        hasLength(3),
      );
    });
  }

  for (final failed in [false, true]) {
    test(
      'public stored session and independent task budget, failure=$failed',
      () async {
        final tasks = ExampleStore();
        final engine = await HarnessEngine.stored(tasks, namespace: 'job');
        final sessions = Sessions(db),
            repository = sessions.session(await sessions.create());
        final session = DurableSession.stored(repository, engine: engine);
        addTearDown(session.close);
        var attempts = 0;
        final client = GeminiClient(
          'fixture',
          '',
          (path, headers, body, stream, cancel) async* {
            attempts++;
            yield {
              'candidates': [
                {
                  'content': {
                    'parts': attempts == 1
                        ? parts
                        : [
                            {'text': 'done'},
                          ],
                  },
                  'finishReason': 'STOP',
                },
              ],
            };
          },
          false,
          128,
        );
        if (failed)
          tasks.beforeCommit = (batch) async {
            if (batch.rows.any((e) => e['type'] == 'budgetReserved'))
              throw StateError('lost budget');
          };
        Future<TurnOutcome> submit(bool resume) => session.submit(
          newId(),
          resume ? '' : 'go',
          null,
          (_) async => true,
          client: client,
          resume: resume,
          outputReserve: 128,
          tokenBudget: 100000,
          taskEnvironment: (tools, gate, deadline) => TaskEnvironment(
            model: model,
            permissionMode: 'default',
            tools: {},
            outputReserve: 128,
          ),
        );
        if (failed) {
          await expectLater(submit(false), throwsA(isA<HostFailure>()));
          expect(attempts, 0);
          await expectLater(engine.close(), throwsA(isA<HostFailure>()));
          expect(tasks.owners, isEmpty);
          return;
        }
        expect((await submit(false)).status, 'paused');
        await entered.future;
        final pause = (await session.read()).pause!;
        release.complete();
        await engine.orchestrator!.wait(
          pause['sessionId'],
          pause['taskWait'],
          Cancellation(),
        );
        expect((await submit(true)).status, 'completed');
        final history = (await session.read()).events;
        final usage = Orchestrator.sessionUsage(
          null,
          history,
          budgets: engine.orchestrator!.tasks.budgets,
        );
        expect(usage.tokens, isPositive);
        await engine.close();
        final next = await HarnessEngine.stored(tasks, namespace: 'job');
        addTearDown(next.close);
        expect(
          Orchestrator.sessionUsage(
            null,
            history,
            budgets: next.orchestrator!.tasks.budgets,
          ),
          usage,
        );
        expect(tasks.reads, 2);
        expect(attempts, 2);
      },
    );
  }
}
