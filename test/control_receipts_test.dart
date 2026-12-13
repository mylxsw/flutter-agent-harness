import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleStore;

class _Client implements ModelClient {
  _Client({
    this.name,
    this.args = const {},
    this.answer = 'ok',
    this.hold = false,
  });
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

void main() {
  for (final stored in [false, true]) {
    group('control receipts stored=$stored', () {
      late Directory root, work, dir;
      late ExampleStore sessions;
      late String id;
      late DurableSession a, b;
      DurableSession open() => stored
          ? DurableSession.stored(
              Sessions(sessions).session(id),
              suppliedWorkspace: work,
            )
          : DurableSession(dir);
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
          expect(await b.cancelPaused('repeat'), first.turnId);
          final next = await pause('next');
          final fresh = open();
          addTearDown(fresh.close);
          expect(await fresh.cancelPaused('repeat'), first.turnId);
          expect(await fresh.cancelAsync('repeat'), first.turnId);
          expect((await fresh.read()).pause?['runId'], next.turnId);
        },
      );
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
