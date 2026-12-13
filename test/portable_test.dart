import 'dart:async';
import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleStore;

void main() {
  late ExampleStore db;
  late Sessions sessions;
  late DurableSession session;
  late String id;
  var effects = 0;
  Future<TurnOutcome> run([String request = 'one']) => session.submit(
    request,
    'commit',
    (history, _) async => history.last['role'] == 'tool'
        ? Reply.answer('ok')
        : Reply.call('post', {}),
    (_) async => true,
    tools: {
      'post': Tool(
        (_) {
          effects++;
          return {'status': 'ok'};
        },
        // diff alone infers a write. Interrupted writes must block replay.
        diff: (_) => 'post',
      ),
    },
  );
  setUp(() async {
    effects = 0;
    db = ExampleStore();
    sessions = Sessions(db);
    id = await sessions.create();
    session = DurableSession.stored(sessions.session(id));
    db.reads = 0;
  });
  tearDown(() async {
    await session.close();
    expect(db.owners, isEmpty);
  });
  test('one snapshot per turn, replay and atomic branch', () async {
    expect((await run()).answer, 'ok');
    expect(db.reads, 1);
    expect((await run()).duplicate, true);
    expect(effects, 1);
    final rows = (await session.read()).events;
    final branch = await sessions.branch(
      id,
      rows.lastWhere((e) => e['type'] == 'modelResponded')['sequence'],
    );
    expect(
      (await sessions.session(branch).history()).last['type'],
      'sessionBranched',
    );
    expect((await session.read()).events, rows);
  });
  test('blocked append excludes writers and precedes effect', () async {
    final entered = Completer<void>(), release = Completer<void>();
    db.beforeCommit = (batch) async {
      if (batch.rows.any((e) => e['type'] == 'toolStarted')) {
        entered.complete();
        await release.future;
      }
    };
    final result = run();
    await entered.future;
    expect(effects, 0);
    await expectLater(run('other'), throwsA(isA<SessionBusy>()));
    expect((await run()).status, 'active');
    release.complete();
    expect((await result).answer, 'ok');
    expect(effects, 1);
  });
  for (final type in [
    'runStarted',
    'modelRequested',
    'approvalRequested',
    'toolStarted',
    'toolFinished',
    'runFinished',
  ]) {
    test(
      'failed $type propagates, releases and stops further execution',
      () async {
        db.beforeCommit = (batch) async {
          if (batch.rows.any((e) => e['type'] == type)) throw StateError(type);
        };
        await expectLater(run(), throwsStateError);
        expect(db.owners, isEmpty);
        expect(effects, ['toolFinished', 'runFinished'].contains(type) ? 1 : 0);
        db.beforeCommit = null;
        if (type == 'toolFinished') {
          expect(await session.recover(), false);
          await expectLater(run('next'), throwsA(isA<UnknownEffect>()));
          final call = (await session.read()).unresolved.single;
          await session.reconcile(call['toolCallId'], 'resolve');
          expect((await session.read()).unresolved, isEmpty);
        }
      },
    );
  }
  test(
    'pause and resume preserve the call and validate checkpoint sequence',
    () async {
      var ready = false;
      Future<TurnOutcome> submit(String key, {int? sequence}) => session.submit(
        key,
        'work',
        (h, _) async => h.last['role'] == 'tool'
            ? Reply.answer('done')
            : Reply.call('wait', {}),
        (_) async => true,
        resume: sequence != null,
        expectedPauseSequence: sequence,
        tools: {
          'wait': Tool(
            (_) => {},
            prepare: (_, ctx) {
              if (!ready) throw const ToolSuspension('awaitingTasks', {});
            },
          ),
        },
      );
      expect((await submit('start')).status, 'paused');
      final seq = (await session.read()).pause!['sequence'] as int;
      await expectLater(submit('stale', sequence: seq - 1), throwsStateError);
      ready = true;
      expect((await submit('resume', sequence: seq)).answer, 'done');
    },
  );
}
