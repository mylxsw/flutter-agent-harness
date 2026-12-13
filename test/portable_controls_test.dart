import 'dart:async';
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
