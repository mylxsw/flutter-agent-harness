import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleStore;

class _Blocked implements ModelClient {
  final entered = Completer<void>();
  @override
  String get adapter => 'test';
  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    entered.complete();
    await cancel.signal;
  }
}

void main() {
  for (final stored in [false, true]) {
    group('control commit stored=$stored', () {
      late ExampleStore db;
      late String id;
      late Directory dir;
      late DurableSession a, b;
      DurableSession open() => stored
          ? DurableSession.stored(Sessions(db).session(id))
          : DurableSession(dir);
      setUp(() async {
        db = ExampleStore();
        if (stored) {
          id = await Sessions(db).create();
        } else {
          final root = Directory.systemTemp.createTempSync('ctrl-');
          addTearDown(() => root.deleteSync(recursive: true));
          dir = SessionStore(Directory('${root.path}/store')).create(root);
        }
        a = open();
        b = open();
      });
      tearDown(() async {
        await a.close();
        await b.close();
      });
      Future<TurnOutcome> send(String key, String text) => a.submit(
        key,
        text,
        (_, _) async => Reply.answer('ok'),
        (_) async => true,
      );
      test(
        'automatic discard wins over the pre-recovery queue snapshot',
        () async {
          final model = _Echo();
          final running = a.submit(
            'one',
            'start',
            null,
            (_) async => true,
            client: model,
          );
          await model.entered.future;
          final receipt = await a.queueAsync('next', requestId: 'q');
          final prefix = (await b.read()).events;
          model.release.complete();
          await running;
          if (stored) {
            db.data[(collection: 'sessions', id: id)] = JournalData(prefix);
          } else {
            File('${dir.path}/events.jsonl').writeAsStringSync(
              '${prefix.map(jsonEncode).join("\n")}\n',
              flush: true,
            );
          }
          final input = (await b.queuedInputAsync())!;
          await expectLater(
            send(input.requestId, input.text),
            throwsStateError,
          );
          final rows = (await b.read()).events.where(
            (e) => e['inputId'] == receipt['inputId'],
          );
          expect(rows.map((e) => e['type']), [
            'inputReceived',
            'inputDiscarded',
          ]);
        },
      );

      test('text receipt cannot authorize attachments', () async {
        await b.queueAsync('first', requestId: 'q');
        await expectLater(
          a.submit(
            'q',
            'first',
            (_, _) async => Reply.answer('wrong'),
            (_) async => true,
            images: [
              ImageContent('image/png', [1, 2, 3]),
            ],
          ),
          throwsFormatException,
        );
        expect((await send('q', 'first')).status, 'completed');
      });

      test(
        'the starting request is reserved before dependency flush',
        () async {
          final tasks = ExampleStore();
          final engine = await HarnessEngine.stored(tasks, namespace: 'tree');
          addTearDown(engine.close);
          final entered = Completer<void>(), release = Completer<void>();
          await a.setBudget('cap', 50000, null, null);
          tasks.beforeCommit = (_) async {
            entered.complete();
            await release.future;
          };
          engine.orchestrator!.tasks.recordBudget('a' * 32, {
            'type': 'budgetReserved',
            'reservationId': 'fixture',
            'tokens': 1,
          });
          final model = _Echo()..release.complete();
          final running = a.submit(
            'key',
            'first',
            null,
            (_) async => true,
            client: model,
            orchestrator: engine.orchestrator,
          );
          await entered.future;
          try {
            await expectLater(
              a.queueAsync('second', requestId: 'key'),
              throwsFormatException,
            );
          } finally {
            release.complete();
            await running;
          }
          expect(
            (await b.read()).events.where((e) => e['type'] == 'inputReceived'),
            isEmpty,
          );
        },
      );

      for (final line in ['\n', '\r', '\r\n']) {
        test('multiline header is protected ${jsonEncode(line)}', () async {
          final text =
              'only a fixture${line}X-API-Key: imagined-record-41${line}end';
          await expectLater(b.queueAsync(text), throwsFormatException);
          final model = _Echo();
          final running = a.submit(
            'one',
            'start',
            null,
            (_) async => true,
            client: model,
          );
          await model.entered.future;
          final receipt = await a.queueAsync(text, requestId: 'q');
          model.release.complete();
          await running;
          expect(receipt['inputTextSha256'], isNotNull);
          expect((await a.queuedInputAsync())?.text, text);
          expect(
            jsonEncode((await b.read()).events),
            isNot(contains('imagined-record-41')),
          );
        });
      }
      test(
        'ordinary tool uses original protected input with isolated evidence',
        () async {
          const text = 'Bearer invented-record-19';
          final model = _Echo();
          final running = a.submit(
            'one',
            'start',
            null,
            (_) async => true,
            client: model,
          );
          await model.entered.future;
          await a.queueAsync(text, requestId: 'q');
          model.release.complete();
          await running;
          final input = (await a.queuedInputAsync())!;
          final seen = <Json>[];
          final notifications = <Json>[];
          final result = await a.submit(
            input.requestId,
            input.text,
            null,
            (_) async => true,
            client: _Echo(text),
            onEvent: notifications.add,
            tools: {
              'echo': Tool((args) {
                seen.add(args);
                return {'echoed': args};
              }),
            },
          );
          expect(result.status, 'completed');
          expect(seen.single['nested'][0]['value'], text);
          final rows = (await b.read()).events;
          for (final list in [rows, notifications]) {
            expect(jsonEncode(list), isNot(contains('invented-record-19')));
          }
          expect(
            rows.firstWhere(
              (e) => e['type'] == 'toolProposed',
            )['argumentsRedacted'],
            true,
          );
        },
      );

      if (!stored)
        test(
          'late control during paused hook cannot cancel this checkpoint',
          () async {
            final entered = Completer<void>(), release = Completer<void>();
            final result = a.submit(
              'run',
              'ask',
              (_, _) async => Reply.call('ping', {}),
              (_) async => true,
              stallRepeat: 1,
              tools: {
                'ping': Tool((_) => {'ok': true}),
              },
              hooks: SessionHooks(
                onTurnFinished: (e, _) async {
                  entered.complete();
                  await release.future;
                },
              ),
            );
            await entered.future;
            try {
              expect(await b.cancelAsync('late'), isNull);
              await Future<void>.delayed(const Duration(milliseconds: 240));
            } finally {
              release.complete();
              expect((await result).status, 'paused');
            }
            await b.recover();
            final state = await b.read();
            expect(state.pause, isNotNull);
            expect(
              state.events.where((e) => e['type'] == 'cancelRequested'),
              isEmpty,
            );
          },
        );
      test('discard invalidates a stale reader before submit', () async {
        final receipt = await a.queueAsync('discard me', requestId: 'q');
        final stale = (await a.queuedInputAsync())!;
        await b.discardInput(receipt['inputId'], 'drop');
        await expectLater(send(stale.requestId, stale.text), throwsStateError);
        expect((await a.read()).starts, isEmpty);
      });
      test(
        'queue ids and message bodies are bound in both directions',
        () async {
          await send('taken', 'one');
          await expectLater(
            b.queueAsync('other', requestId: 'taken'),
            throwsFormatException,
          );
          await b.queueAsync('two', requestId: 'new');
          await expectLater(send('new', 'different'), throwsFormatException);
          expect((await send('new', 'two')).status, 'completed');
        },
      );
      test('protected active followup stays local without MCP', () async {
        final model = _Blocked();
        final running = a.submit(
          'start',
          'hello',
          null,
          (_) async => true,
          client: model,
        );
        await model.entered.future;
        const secret = 'Bearer fictional-queue-fixture';
        try {
          final receipt = await a.queueAsync(secret, requestId: 'private');
          expect(receipt['inputTextSha256'], isNotNull);
          expect((await a.queuedInputAsync())!.text, secret);
          expect(await b.queuedInputAsync(), isNull);
          expect(
            jsonEncode((await b.read()).events),
            isNot(contains('fictional-queue-fixture')),
          );
        } finally {
          await a.cancelAsync('stop');
          await running;
        }
      });
      test(
        'committed cancellation beats interrupted approval on direct resume',
        () async {
          final entered = Completer<void>(), release = Completer<void>();
          var writes = 0;
          final tools = {
            'post': Tool((_) {
              writes++;
              return {'ok': true};
            }, diff: (_) => 'post'),
          };
          final current = a.submit(
            'key',
            'do',
            (_, _) async => Reply.call('post', {}),
            (_) async {
              entered.complete();
              await release.future;
              return true;
            },
            tools: tools,
          );
          await entered.future;
          final turn = await a.cancelAsync('stop');
          release.complete();
          await current;
          expect(turn, isNotNull);
          final rows = (await a.read()).events;
          final start = rows.indexWhere(
            (row) => row['type'] == 'cancelRequested',
          );
          final end = rows.indexWhere((row) => row['type'] == 'runFinished');
          expect(start, greaterThan(0));
          expect(end, greaterThan(start));
          for (int n = start + 1; n <= end; n++) {
            final prefix = rows.take(n).toList();
            if (stored) {
              db.data[(collection: 'sessions', id: id)] = JournalData(prefix);
            } else {
              File('${dir.path}/events.jsonl').writeAsStringSync(
                '${prefix.map(jsonEncode).join("\n")}\n',
                flush: true,
              );
            }
            final reopened = open();
            try {
              await expectLater(
                reopened.submit(
                  'resume',
                  '',
                  (_, _) async => Reply.answer('unexpected'),
                  (_) async => true,
                  resume: true,
                  tools: tools,
                ),
                throwsStateError,
              );
              final state = await reopened.read();
              expect(state.pause, isNull);
              expect(state.finishes[turn]?['status'], 'cancelled');
              expect(await reopened.recover(), isFalse);
              expect(writes, 0);
            } finally {
              await reopened.close();
            }
          }
        },
      );
      if (!stored)
        for (final isLate in [true, false]) {
          test(
            'forwarded file cancellation requires a journal receipt late=$isLate',
            () async {
              if (isLate) {
                late Future<String?> forwarding;
                final result = await a.submit(
                  'key',
                  'do',
                  (_, _) async => Reply.answer('yes'),
                  (_) async => false,
                  onEvent: (e) {
                    if (e['type'] == 'modelResponded')
                      forwarding = b.cancelAsync('last');
                  },
                );
                expect(result.status, 'completed');
                expect(await forwarding, isNull);
              } else {
                final client = _Blocked();
                final turn = a.submit(
                  'start',
                  'hello',
                  null,
                  (_) async => true,
                  client: client,
                );
                await client.entered.future;
                final accepted = await b.cancelAsync('from-other');
                expect(
                  (await b.read()).events.any(
                    (e) =>
                        e['type'] == 'cancelRequested' &&
                        e['requestId'] == 'from-other',
                  ),
                  true,
                );
                expect((await turn).turnId, accepted);
              }
            },
          );
        }
    });
  }

  for (final stored in [true, false]) {
    test(
      'queued followups survive reopen and discard stored=$stored',
      () async {
        final db = ExampleStore();
        final sessions = Sessions(db);
        final id = await sessions.create();
        Directory? directory;
        if (!stored) {
          final root = Directory.systemTemp.createTempSync('control-');
          addTearDown(() => root.deleteSync(recursive: true));
          directory = SessionStore(
            Directory('${root.path}/store'),
          ).create(root);
        }
        DurableSession open() => stored
            ? DurableSession.stored(sessions.session(id))
            : DurableSession(directory!);
        final first = open();
        final receipt = await first.queueAsync('first', requestId: 'key');
        expect(await first.queueAsync('first', requestId: 'key'), receipt);
        await expectLater(
          first.queueAsync('changed', requestId: 'key'),
          throwsFormatException,
        );
        await first.queueAsync('second', requestId: 'key2');
        await first.close();
        final again = open();
        addTearDown(again.close);
        expect((await again.queuedInputAsync())!.text, 'first');
        final discard = await again.discardInput(receipt['inputId'], 'discard');
        expect(
          await again.discardInput(receipt['inputId'], 'discard'),
          discard,
        );
        final next = (await again.queuedInputAsync())!;
        expect(next.text, 'second');
        await again.submit(
          next.requestId,
          next.text,
          (_, _) async => Reply.answer('ok'),
          (_) async => true,
        );
        expect(await again.queuedInputAsync(), isNull);
      },
    );
  }
  test('stored cancel waits for journal and replays once', () async {
    final db = ExampleStore();
    final sessions = Sessions(db);
    final key = await sessions.create();
    final session = DurableSession.stored(sessions.session(key));
    final model = _Blocked();
    final turn = session.submit(
      'start',
      'go',
      null,
      (_) async => true,
      client: model,
    );
    await model.entered.future;
    await session.queueAsync('next');
    expect((await session.queuedInputAsync())!.text, 'next');
    final entered = Completer<void>(), release = Completer<void>();
    db.beforeCommit = (batch) async {
      if (batch.rows.any((r) => r['type'] == 'cancelRequested')) {
        entered.complete();
        await release.future;
      }
    };
    var done = false;
    final cancel = session.cancelAsync('stop').whenComplete(() => done = true);
    await entered.future;
    expect(done, isFalse);
    release.complete();
    final result = await turn;
    expect(await cancel, result.turnId);
    expect(result.status, 'cancelled');
    await session.close();
    final reopened = DurableSession.stored(sessions.session(key));
    expect(await reopened.cancelAsync('stop'), result.turnId);
    expect(await reopened.cancelAsync('another'), isNull);
    expect(
      (await reopened.read()).events.where(
        (r) => r['type'] == 'cancelRequested',
      ),
      hasLength(1),
    );
    await reopened.close();
  });
  test(
    'sibling uncertainty blocks only its logical workspace until reconciled',
    () async {
      final db = ExampleStore();
      final sessions = Sessions(db);
      Future<DurableSession> open(String w) async => DurableSession.stored(
        sessions.session(await sessions.create(workspace: w)),
      );
      final first = await open('tenant'),
          second = await open('tenant'),
          other = await open('other');
      for (final session in [first, second, other]) {
        addTearDown(session.close);
      }
      db.beforeCommit = (batch) async {
        if (batch.rows.any((r) => r['type'] == 'toolFinished'))
          throw StateError('lost receipt');
      };
      await expectLater(
        first.submit(
          'one',
          'write',
          (_, _) async => Reply.call('post', {}),
          (_) async => true,
          tools: {
            'post': Tool((_) => {'ok': true}, diff: (_) => 'post'),
          },
        ),
        throwsStateError,
      );
      db.beforeCommit = null;
      var calls = 0;
      Future<TurnOutcome> submit(DurableSession s) =>
          s.submit('two', 'next', (_, _) async {
            calls++;
            return Reply.answer('ok');
          }, (_) async => true);
      await expectLater(submit(second), throwsA(isA<UnknownEffect>()));
      expect(calls, 0);
      expect((await submit(other)).status, 'completed');
      await first.reconcile(
        (await first.read()).unresolved.single['toolCallId'],
        'resolve',
      );
      expect((await submit(second)).status, 'completed');
    },
  );
}

class _Echo implements ModelClient {
  _Echo([this.text]);
  final String? text;
  final entered = Completer<void>(), release = Completer<void>();
  @override
  String get adapter => 'fixture';
  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    if (text == null) {
      entered.complete();
      await release.future;
    } else if (history.last['role'] == 'user') {
      expect(history.last['text'], text);
      yield CallFragment(
        0,
        jsonEncode({
          'nested': [
            {'value': text},
          ],
        }),
        name: 'echo',
        id: 'fixture',
      );
      yield AttemptCompleted('toolUse', 'tool_use');
      return;
    }
    yield TextDelta('ok');
    yield AttemptCompleted('endTurn', 'stop');
  }
}
