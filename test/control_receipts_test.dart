import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleStore, ExampleDocuments;

class _Client implements ModelClient {
  _Client({
    this.name,
    this.args = const {},
    this.answer = 'ok',
    this.hold = false,
  });
  final requests = <List<Json>>[];
  final String? name;
  final Json args;
  final String answer;
  final bool hold;
  final entered = Completer<List<Json>>(), release = Completer<void>();
  @override
  String get adapter => 'fixture';
  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    requests.add(history.toList());
    if (!entered.isCompleted) {
      entered.complete(history.toList());
      if (hold) await release.future;
      if (name != null) {
        yield CallFragment(0, jsonEncode(args), name: name, id: 'job');
        yield AttemptCompleted('toolUse', 'tool_use');
        return;
      }
    }
    yield TextDelta(answer);
    yield AttemptCompleted('endTurn', 'stop');
  }
}

class _SlowRules extends ExampleDocuments {
  final entered = Completer<void>(), release = Completer<void>();
  @override
  Future<T> transact<T>(
    JournalKey key,
    ({T result, Json? replacement}) Function(Json?) change,
  ) async {
    final update = change(jsonDecode(values[key] ?? 'null') as Json?);
    if (update.replacement != null) {
      if (key.collection == 'rules') {
        entered.complete();
        await release.future;
      }
      values[key] = jsonEncode(update.replacement);
    }
    return update.result;
  }
}

void main() {
  for (final stored in [false, true]) {
    group('control receipts stored=$stored', () {
      late Directory root, work, dir;
      late ExampleStore sessions;
      late String id;
      late DurableSession a, b;
      DurableSession open({bool custom = false}) {
        String mask(String text) =>
            text.replaceAll(RegExp(r"Bearer \S+"), "[redacted]");
        return stored
            ? DurableSession.stored(
                Sessions(sessions).session(id),
                suppliedWorkspace: work,
                redactJournal: custom ? mask : null,
              )
            : DurableSession(dir, redactJournal: custom ? mask : null);
      }

      setUp(() async {
        root = Directory.systemTemp.createTempSync('receipt-');
        work = Directory('${root.path}/work')..createSync();
        sessions = ExampleStore();
        dir = SessionStore(Directory('${root.path}/store')).create(work);
        id = stored
            ? await Sessions(sessions).create()
            : dir.uri.pathSegments.reversed.skip(1).first;
        a = open();
        b = open();
      });
      tearDown(() async {
        await a.close();
        await b.close();
        root.deleteSync(recursive: true);
      });
      Future<String> enqueue(String value) async {
        final model = _Client(hold: true);
        final started = a.submit(
          'start',
          'first',
          null,
          (_) async => true,
          client: model,
        );
        await model.entered.future;
        final text = 'Bearer $value';
        try {
          await a.queueAsync(text, requestId: 'q');
        } finally {
          model.release.complete();
          await started;
        }
        return (await a.queuedInputAsync())!.text;
      }

      test(
        'approval decisions cannot change a proposed path or payload',
        () async {
          await a.submit(
            'first',
            'write',
            null,
            (_) async => false,
            client: _Client(
              name: 'write_file',
              args: {'path': 'alpha', 'content': 'sample'},
            ),
            policy: PolicyOptions(
              decide: (request) async {
                request['arguments']['path'] = 'beta';
                request['resource']['path'] = 'beta';
                request['offers'].clear();
                return 'once';
              },
            ),
          );
          expect(File('${work.path}/alpha').readAsStringSync(), 'sample');
          expect(File('${work.path}/beta').existsSync(), false);
          expect(jsonEncode((await b.read()).events), isNot(contains('beta')));
        },
      );
      for (final custom in [false, true]) {
        Future<void> setupMask() async {
          if (custom) {
            await a.close();
            a = open(custom: true);
          }
        }

        test(
          'async grant owns the input boundary until its commit custom=$custom',
          () async {
            await setupMask();
            final docs = _SlowRules();
            final rules = Rules(
              docs,
              work.resolveSymbolicLinksSync(),
              workspace: Workspace(work),
            );
            final run = a.submit(
              'commit',
              'write',
              null,
              (_) async => false,
              client: _Client(
                name: 'write_file',
                args: {'path': 'fixture-grant', 'content': 'sample'},
              ),
              policy: PolicyOptions(
                storedRules: rules,
                decide: (_) async => 'workspace',
              ),
            );
            await Future.any([run, docs.entered.future]);
            try {
              await expectLater(
                a.queueAsync('Bearer fixture-grant', requestId: 'later'),
                throwsA(isA<SessionBusy>()),
              );
            } finally {
              docs.release.complete();
              await run;
            }
            expect((await rules.history()), hasLength(1));
            expect(
              (await b.read()).events.where(
                (r) => r['type'] == 'inputReceived',
              ),
              isEmpty,
            );
            expect(File('${work.path}/fixture-grant').existsSync(), true);
          },
        );

        test(
          'new protected scope while grant intent commits closes without a rule custom=$custom',
          () async {
            await setupMask();
            Future<Json>? fileReceipt;
            final staged = Completer<void>(), go = Completer<void>();
            const marker = 'fixture-scope-92';
            final home = Directory('${root.path}/rules');
            sessions.beforeCommit = (batch) async {
              if (batch.rows.any(
                (r) => r['type'] == 'workspaceGrantRequested',
              )) {
                staged.complete();
                await go.future;
              }
            };
            final pending = a.submit(
              'first',
              'hello',
              null,
              (_) async => true,
              client: _Client(
                name: 'write_file',
                args: {'path': marker, 'content': 'sample'},
              ),
              onEvent: (e) {
                if (!stored && e['type'] == 'workspaceGrantRequested') {
                  fileReceipt = a.queueAsync(
                    'Bearer $marker',
                    requestId: 'protected',
                  );
                  staged.complete();
                }
              },
              policy: PolicyOptions(
                policyHome: home,
                decide: (_) async => 'workspace',
              ),
            );
            await Future.any([pending, staged.future]);
            final receipt =
                fileReceipt ??
                a.queueAsync('Bearer $marker', requestId: 'protected');
            go.complete();
            await receipt;
            await pending;
            expect(
              RuleStore(home, work.resolveSymbolicLinksSync()).history(),
              isEmpty,
            );
            expect(File('${work.path}/$marker').existsSync(), isFalse);
            await b.recover();
            final rows = (await b.read()).events;
            final intent = rows.singleWhere(
              (e) => e['type'] == 'workspaceGrantRequested',
            );
            expect(
              rows.singleWhere(
                (e) => e['type'] == 'workspaceGrantAborted',
              )['operationId'],
              intent['operationId'],
            );
            expect(
              rows.singleWhere(
                (e) => e['type'] == 'approvalDecided',
              )['approved'],
              false,
            );
          },
        );
      }
      test(
        'protected inherited mode is rejected before task admission',
        () async {
          final engine = await HarnessEngine.stored(
            ExampleStore(),
            namespace: 'tasks',
          );
          addTearDown(engine.close);
          final runtime = engine.orchestrator!;
          await a.submit(
            'try',
            'hello',
            null,
            (_) async => true,
            client: _Client(
              name: 'task_dispatch',
              args: {
                'title': 'job',
                'target': 'subagent:reviewer',
                'workspaceMode': 'inherit_readonly',
                'prompt': 'task',
              },
            ),
            orchestrator: runtime,
            taskEnvironment: (_, _, _) => TaskEnvironment(
              model: () => _Client(),
              tools: {},
              permissionMode: 'default',
              redact: (s) => s == 'default' ? 'masked' : s,
            ),
          );
          expect(runtime.tasks.records, isEmpty);
        },
      );
      test('configuration reads are bounded per evidence event', () async {
        final engine = await HarnessEngine.stored(
          ExampleStore(),
          namespace: 'tasks',
        );
        addTearDown(engine.close);
        var reads = 0;
        final caps = LocalCapabilities(
          {},
          environment: {},
          currentConfiguration: () {
            reads++;
            return {};
          },
        );
        addTearDown(caps.close);
        Future<int> count(int n, {bool withArgs = false}) async {
          reads = 0;
          await a.submit(
            'list-$n-$withArgs',
            'list',
            null,
            (_) async => true,
            client: _Client(
              name: 'entries',
              args: {if (withArgs) 'items': List.generate(n, (i) => 'item$i')},
            ),
            tools: {
              'entries': Tool(
                (_) => {
                  'entries': List.generate(
                    n,
                    (i) => {'name': 'item$i', 'size': i},
                  ),
                },
              ),
            },
            orchestrator: engine.orchestrator,
            taskEnvironment: (_, _, _) => TaskEnvironment(
              model: () => _Client(),
              tools: {},
              permissionMode: 'default',
              redact: (s) => caps.secrets.any(s.contains) ? 'masked' : s,
              redactScalar: (v) => caps.secrets.contains('$v'),
            ),
          );
          return reads;
        }

        expect(await count(300), 1);
        final one = await count(1, withArgs: true);
        expect(one, greaterThan(0));
        expect(await count(300, withArgs: true), one);
      });
      test('configured scalars masked in parent and task journal', () async {
        final db = ExampleStore();
        final engine = await HarnessEngine.stored(db, namespace: 'tasks');
        addTearDown(engine.close);
        final runtime = engine.orchestrator!;
        final visible = <Json>[];
        await a.submit(
          'try',
          'hello',
          null,
          (_) async => true,
          client: _Client(
            name: 'task_dispatch',
            args: {
              'title': 'job',
              'target': 'subagent:reviewer',
              'workspaceMode': 'inherit_readonly',
              'prompt': 'task',
              'watch': {'pollIntervalMs': 874125},
            },
          ),
          onEvent: visible.add,
          orchestrator: runtime,
          taskEnvironment: (_, _, _) => TaskEnvironment(
            model: () => _Client(),
            tools: {},
            permissionMode: 'default',
            redactScalar: (s) => s == 874125,
          ),
        );
        expect(runtime.tasks.records, isEmpty);
        expect(
          jsonEncode([(await b.read()).events, visible]),
          isNot(contains('874125')),
        );
      });
      test('terminal denial survives redaction and retry', () async {
        String scrub(String text) => text == 'denied' ? 'masked' : text;
        final s = stored
            ? DurableSession.stored(
                Sessions(sessions).session(id),
                suppliedWorkspace: work,
                redactJournal: scrub,
              )
            : DurableSession(dir, redactJournal: scrub);
        addTearDown(s.close);
        Future<TurnOutcome> submit() => s.submit(
          'deny',
          'hi',
          null,
          (_) async => false,
          client: _Client(),
          hooks: SessionHooks(
            beforeTurn: (_, _) => const HookDecision.deny('no'),
          ),
        );
        expect((await submit()).status, 'denied');
        expect(await b.cancelAsync('late'), isNull);
        expect((await submit()).status, 'denied');
      });
      test('status observer cannot change steering text or metadata', () async {
        final model = _Client(hold: true);
        final running = a.submit(
          'first',
          'hi',
          null,
          (_) async => true,
          client: model,
          onEvent: (e) {
            if (e['type'] == 'inputApplied') {
              e['text'] = 'mutated';
              e['boundary']['kind'] = 'mutated';
            }
          },
        );
        await model.entered.future;
        await a.steerAsync('original', requestId: 'steer');
        model.release.complete();
        await running;
        expect(jsonEncode(model.requests.last), contains('original'));
        expect(jsonEncode(model.requests.last), isNot(contains('mutated')));
        expect(jsonEncode((await b.read()).events), isNot(contains('mutated')));
      });
      test('same queue receipt during consumption', () async {
        final original = await a.queueAsync('first', requestId: 'q');
        final model = _Client(hold: true);
        final running = a.submit(
          'q',
          'first',
          null,
          (_) async => true,
          client: model,
        );
        await model.entered.future;
        try {
          for (final s in [a, b]) {
            final retry = await s.queueAsync('first', requestId: 'q');
            expect(retry, original);
            retry['text'] = 'second';
            retry['origin']['client'] = 'changed';
            await expectLater(
              s.queueAsync('second', requestId: 'q'),
              throwsFormatException,
            );
            expect(await s.queueAsync('first', requestId: 'q'), original);
          }
        } finally {
          model.release.complete();
          await running;
        }
      });
      test('cancel receipt cannot target a later pause', () async {
        Future<TurnOutcome> pause(String request) => a.submit(
          request,
          'ask',
          (_, _) async => Reply.call('ping', {}),
          (_) async => true,
          stallRepeat: 1,
          tools: {
            'ping': Tool((_) => {'ok': true}),
          },
        );
        final first = await pause('first');
        expect(await a.cancelPaused('stop'), first.turnId);
        expect(await b.cancelPaused('stop'), first.turnId);
        final second = await pause('second');
        final reopened = open();
        addTearDown(reopened.close);
        expect(await reopened.cancelPaused('stop'), first.turnId);
        await reopened.recover();
        final state = await b.read();
        expect(state.pause?['runId'], second.turnId);
        expect(
          state.events.where((e) => e['type'] == 'cancelRequested'),
          hasLength(1),
        );
      });
      for (final kind in ['session', 'workspace']) {
        test('protected scope cannot grant $kind', () async {
          const marker = 'fixture-scope-15';
          final text = await enqueue(marker);
          final home = Directory('${root.path}/rules');
          final seen = <Json>[];
          await a.submit(
            'q',
            text,
            null,
            (_) async => true,
            client: _Client(
              name: 'write_file',
              args: {'path': marker, 'content': 'sample'},
            ),
            policy: PolicyOptions(policyHome: home, decide: (_) async => kind),
            onEvent: seen.add,
          );
          final rows = (await b.read()).events;
          expect(jsonEncode([rows, seen]).contains(marker), isFalse);
          expect(
            rows.singleWhere((e) => e['type'] == 'approvalRequested')['offers'],
            ['once'],
          );
          expect(
            rows.where(
              (e) =>
                  e['type'] == 'grantRecorded' ||
                  e['type'] == 'workspaceGrantRequested',
            ),
            isEmpty,
          );
          expect(
            RuleStore(home, work.resolveSymbolicLinksSync()).history(),
            isEmpty,
          );
        });
      }
      test(
        'committed cancel receipt remains readable under another lease',
        () async {
          final first = await a.submit(
            'start',
            'ask',
            (_, _) async => Reply.call('ping', {}),
            (_) async => true,
            stallRepeat: 1,
            tools: {
              'ping': Tool((_) => {'ok': true}),
            },
          );
          expect(await b.cancelPaused('stop'), first.turnId);
          final model = _Client(hold: true);
          final active = a.submit(
            'next',
            'next',
            null,
            (_) async => true,
            client: model,
          );
          await model.entered.future;
          try {
            expect(await b.cancelPaused('stop'), first.turnId);
            await expectLater(
              b.cancelPaused('new'),
              throwsA(isA<SessionBusy>()),
            );
          } finally {
            model.release.complete();
            expect((await active).status, 'completed');
          }
        },
      );
      test(
        'a second request completing cancellation has its own receipt',
        () async {
          Future<TurnOutcome> pause(String request) => a.submit(
            request,
            'ask',
            (_, _) async => Reply.call('ping', {}),
            (_) async => true,
            stallRepeat: 1,
            tools: {
              'ping': Tool((_) => {'ok': true}),
            },
          );
          final first = await pause('first');
          final writer = await a.repository.open();
          writer.record({
            'type': 'cancelRequested',
            'runId': first.turnId,
            'turnId': first.turnId,
            'requestId': 'original',
          });
          await writer.close();
          String scrub(String text) => text == 'cancelled' ? 'masked' : text;
          final helper = stored
              ? DurableSession.stored(
                  Sessions(sessions).session(id),
                  suppliedWorkspace: work,
                  redactJournal: scrub,
                )
              : DurableSession(dir, redactJournal: scrub);
          addTearDown(helper.close);
          expect(await helper.cancelPaused('repeat'), first.turnId);
          expect(
            (await b.read()).finishes[first.turnId]?['status'],
            'cancelled',
          );
          final next = await pause('next');
          final fresh = open();
          addTearDown(fresh.close);
          expect(await fresh.cancelPaused('repeat'), first.turnId);
          expect(await fresh.cancelAsync('repeat'), first.turnId);
          expect((await fresh.read()).pause?['runId'], next.turnId);
        },
      );
      for (final field in ['pollIntervalMs', 'stallAfterMs', 'deadlineMs']) {
        test('watch $field cannot persist protected controls', () async {
          final text = await enqueue('874125');
          final db = ExampleStore();
          final engine = stored
              ? await HarnessEngine.stored(db, namespace: 'jobs')
              : HarnessEngine(taskDirectory: dir.parent);
          addTearDown(engine.close);
          final runtime = engine.orchestrator!;
          await a.submit(
            'q',
            text,
            null,
            (_) async => true,
            client: _Client(
              name: 'task_dispatch',
              args: {
                'title': 'watch',
                'target': 'subagent:reviewer',
                'workspaceMode': 'inherit_readonly',
                'prompt': 'check',
                'watch': {field: 874125},
              },
            ),
            orchestrator: runtime,
            taskEnvironment: (_, _, _) => TaskEnvironment(
              model: () => _Client(),
              tools: {},
              permissionMode: 'default',
            ),
          );
          expect(runtime.tasks.records, isEmpty);
          for (final data in db.data.values)
            expect(jsonEncode(data.rows), isNot(contains('"$field":874125')));
          for (final file
              in root
                  .listSync(recursive: true)
                  .whereType<File>()
                  .where((f) => f.path.endsWith('.jsonl')))
            expect(file.readAsStringSync(), isNot(contains('"$field":874125')));
        });
      }
      for (final value in [874125, true, 984126, 'invented-route-19']) {
        test(
          'protected task value $value never persists in route or output',
          () async {
            final text = await enqueue('$value');
            final db = ExampleStore();
            final engine = stored
                ? await HarnessEngine.stored(db, namespace: 'jobs')
                : HarnessEngine(taskDirectory: dir.parent);
            addTearDown(engine.close);
            final runtime = engine.orchestrator!;
            final model = _Client(
              name: 'task_dispatch',
              args: {
                'title': 'fixture',
                'target': value is String ? 'cli:$value' : 'subagent:reviewer',
                'workspaceMode': 'inherit_readonly',
                'prompt': 'check',
                'outputSchema': {
                  'type': 'object',
                  'required': ['value'],
                  if (value == 984126)
                    'properties': {
                      'value': {'type': 'integer'},
                    },
                },
              },
            );
            await a.submit(
              'q',
              text,
              null,
              (_) async => true,
              client: model,
              orchestrator: runtime,
              taskEnvironment: (_, _, _) => TaskEnvironment(
                model: () => _Client(answer: jsonEncode({'value': value})),
                tools: {},
                permissionMode: 'default',
              ),
            );
            if (value is String) {
              expect(runtime.tasks.records, isEmpty);
            } else {
              final task = runtime.tasks.records.single;
              await runtime.wait(id, {
                'taskIds': [task.id],
              }, Cancellation());
              final result = runtime.statusFor(id, task.id);
              if (value == 984126) {
                expect(result['state'], 'failed');
                expect(result['output'], isNull);
              } else {
                expect(result['output'], {'value': '[redacted]'});
              }
            }
            final all = [
              for (final d in db.data.values) jsonEncode(d.rows),
              for (final f in root.listSync(recursive: true).whereType<File>())
                if (f.path.endsWith('.jsonl')) f.readAsStringSync(),
            ];
            for (final source in all) {
              expect(
                source.contains(value is String ? value : '"value":$value'),
                isFalse,
              );
            }
          },
        );
      }
      test('approval scope and payload mask a protected path', () async {
        const marker = 'invented-path-73';
        final text = await enqueue(marker);
        final seen = <Json>[];
        final r = await a.submit(
          'q',
          text,
          null,
          (_) async => true,
          policy: PolicyOptions(),
          client: _Client(
            name: 'write_file',
            args: {'path': marker, 'content': 'sample'},
          ),
          onEvent: seen.add,
        );
        expect(r.status, 'completed');
        expect(File('${work.path}/$marker').readAsStringSync(), 'sample');
        for (final rows in [seen, (await b.read()).events]) {
          expect(
            rows.any(
              (e) =>
                  e['type'] == 'approvalRequested' && e['offeredScope'] == null,
            ),
            isTrue,
          );
          expect(jsonEncode(rows).contains(marker), isFalse);
        }
      });
      for (final value in [874125, true]) {
        test('scalar $value is masked only in evidence', () async {
          final text = await enqueue('$value');
          final seen = <Json>[], actual = <Json>[];
          await a.submit(
            'q',
            text,
            null,
            (_) async => true,
            client: _Client(
              name: 'echo',
              args: {
                'nested': [value],
              },
            ),
            tools: {
              'echo': Tool((args) {
                actual.add(args);
                return args;
              }),
            },
            onEvent: seen.add,
          );
          expect(actual.single['nested'], [value]);
          for (final rows in [seen, (await b.read()).events]) {
            final call = rows.firstWhere((e) => e['type'] == 'toolProposed');
            expect(call['arguments']['nested'], ['[redacted]']);
            expect(call['argumentsRedacted'], true);
          }
        });
      }
      test('task ledger shares input protection and host redaction', () async {
        const marker = 'invented-title-19';
        final text = await enqueue(marker);
        final db = ExampleStore();
        final engine = stored
            ? await HarnessEngine.stored(db, namespace: 'jobs')
            : HarnessEngine(taskDirectory: dir.parent);
        addTearDown(engine.close);
        final runtime = engine.orchestrator!;
        final child = _Client(answer: 'answer $marker extra-fixture');
        final model = _Client(
          name: 'task_dispatch',
          args: {
            'title': marker,
            'target': 'subagent:reviewer',
            'workspaceMode': 'inherit_readonly',
            'prompt': 'review $marker',
          },
        );
        final r = await a.submit(
          'q',
          text,
          null,
          (_) async => true,
          client: model,
          orchestrator: runtime,
          taskEnvironment: (_, _, _) => TaskEnvironment(
            model: () => child,
            tools: {},
            permissionMode: 'default',
            workspace: work.path,
            redact: (s) => s.replaceAll('extra-fixture', '[masked]'),
          ),
        );
        expect(r.status, 'completed');
        final job = runtime.tasks.records.single;
        await runtime.wait(id, {
          'taskIds': [job.id],
        }, Cancellation());
        expect(jsonEncode(await child.entered.future), contains(marker));
        final status = runtime.statusFor(id, job.id);
        expect(status['state'], 'succeeded');
        final evidence = jsonEncode([
          status,
          (await b.read()).events,
          for (final d in db.data.values) d.rows,
          for (final f in root.listSync(recursive: true).whereType<File>())
            if (f.path.endsWith('.jsonl')) f.readAsStringSync(),
        ]);
        expect(evidence.contains(marker), isFalse);
        expect(evidence.contains('extra-fixture'), isFalse);
        expect(evidence, contains('[masked]'));
      });
    });
  }
}
