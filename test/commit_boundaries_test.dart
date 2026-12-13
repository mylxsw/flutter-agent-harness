import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleStore;

class _Log extends MemoryLog implements BufferedEventLog {
  _Log(this.before);
  final Future<void> Function(String) before;
  @override
  Future<void> flush() => before(events.last['type']);
}

class _Client implements ModelClient {
  _Client({this.hold});
  final Completer<void>? hold;
  int calls = 0;
  @override
  String get adapter => 'fixture';
  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    calls++;
    if (calls == 1 && hold != null) {
      hold!.complete();
      await cancel.signal;
      return;
    }
    yield TextDelta(
      jsonEncode({
        'goal': 'short',
        'progress': [],
        'decisions': [],
        'files': [],
        'openItems': [],
        'notes': 'fixture',
      }),
    );
    yield AttemptCompleted(
      'endTurn',
      'stop',
      continuation: {'opaque': 'token'},
    );
  }
}

Future<bool> competingWriter(String path) => Isolate.run(() async {
  final repo = FileSessionRepository(Directory(path));
  try {
    final writer = await repo.open();
    writer.close();
    return false;
  } on SessionBusy {
    return true;
  }
});

void main() {
  test('direct finish follows durable event exactly once', () async {
    final order = <String>[];
    final log = _Log((type) async {
      if (type == 'runFinished') order.add('commit');
    });
    final status = await Run(
      log: log,
      model: (_, _) async => Reply.answer('ok'),
      observe: (e) {
        if (e['type'] == 'runFinished') order.add('observed');
      },
      onFinished: order.add,
    ).execute('test');
    expect(status, 'completed');
    expect(order, ['commit', 'observed', 'completed']);
  });
  for (final cancel in [false, true]) {
    test(
      'direct Run never announces a failed terminal commit, cancel=$cancel',
      () async {
        final token = Cancellation(), statuses = <String>[];
        final log = _Log((type) async {
          if (type == 'runFinished') throw StateError('lost');
        });
        final run = Run(
          log: log,
          model: (_, _) async => Reply.answer('ok'),
          deadline: cancel ? DateTime.utc(2000) : null,
          cancellation: token,
          onPause: () async => token.cancel(),
          onFinished: statuses.add,
        );
        await expectLater(run.execute('go'), throwsStateError);
        expect(log.events.last['status'], cancel ? 'cancelled' : 'completed');
        expect(statuses, isEmpty);
      },
    );
  }
  test('a transient flush failure escapes without a second flush', () async {
    var failures = 0, calls = 0;
    final error = StateError('one time');
    final log = _Log((type) async {
      if (type == 'toolStarted' && failures++ == 0) throw error;
    });
    final run = Run(
      log: log,
      tools: {'act': Tool((_) => fail('unexpected effect'))},
      model: (_, _) async =>
          ++calls == 1 ? Reply.call('act', {}) : Reply.answer('no'),
    );
    await expectLater(run.execute('run'), throwsA(same(error)));
    expect(calls, 1);
    expect(failures, 1);
    expect(log.events.last['type'], 'toolStarted');
  });
  for (final stage in ['toolProposed', 'modelRequested', 'toolStarted']) {
    for (final cancel in [true, false]) {
      test('stop after waiting for $stage, cancel=$cancel', () async {
        var now = DateTime.utc(2030), prepares = 0, effects = 0, models = 0;
        final token = Cancellation(),
            entered = Completer<void>(),
            release = Completer<void>();
        final log = _Log((type) async {
          if (type == stage && !entered.isCompleted) {
            entered.complete();
            await release.future;
          }
        });
        final result = Run(
          log: log,
          cancellation: token,
          clock: () => now,
          deadline: now.add(const Duration(seconds: 1)),
          tools: {
            'act': Tool(
              (_) {
                effects++;
                return {};
              },
              prepare: (_, _) {
                prepares++;
              },
            ),
          },
          model: (_, _) async =>
              ++models == 1 ? Reply.call('act', {}) : Reply.answer('no'),
        ).execute('run');
        await entered.future;
        if (cancel) {
          token.cancel();
        } else {
          now = now.add(const Duration(seconds: 2));
        }
        release.complete();
        expect(await result, cancel ? 'cancelled' : 'paused');
        expect(prepares, stage == 'toolStarted' ? 1 : 0);
        expect(effects, 0);
        expect(models, stage == 'modelRequested' ? 0 : 1);
        expect(Transcript.fold(log.events).unresolved, isEmpty);
      });
    }
  }
  test('a different isolate cannot acquire the same session', () async {
    final root = Directory.systemTemp.createTempSync();
    addTearDown(() => root.deleteSync(recursive: true));
    final dir = SessionStore(Directory('${root.path}/data')).create(root);
    final writer = await FileSessionRepository(dir).open();
    try {
      expect(await competingWriter(dir.path), true);
    } finally {
      writer.close();
    }
    expect(await competingWriter(dir.path), false);
  });

  late ExampleStore db;
  late Sessions sessions;
  late DurableSession session;
  late String id;
  group('real model client', () {
    setUp(() async {
      db = ExampleStore();
      sessions = Sessions(db);
      id = await sessions.create();
      session = DurableSession.stored(sessions.session(id));
    });
    tearDown(() async {
      await session.close();
      expect(db.owners, isEmpty);
    });
    for (final type in [
      'budgetReserved',
      'inputReceived',
      'compactionCommitted',
    ]) {
      test('failed $type is never announced', () async {
        final events = <Json>[];
        final hold = type == 'inputReceived' ? Completer<void>() : null;
        final client = _Client(hold: hold);
        if (type == 'compactionCommitted') {
          for (var i = 0; i < 4; i++) {
            await session.submit(
              'seed$i',
              'old context $i ' * 300,
              null,
              (_) async => false,
              client: client,
            );
          }
        }
        final rejected = Completer<void>();
        db.beforeCommit = (batch) async {
          if (batch.rows.any((r) => r['type'] == type)) {
            rejected.complete();
            throw StateError('failed $type');
          }
        };
        final cancel = Cancellation();
        final run = session.submit(
          'run',
          'work',
          null,
          (_) async => false,
          client: client,
          tokenBudget: 100000,
          outputReserve: 128,
          contextWindow: 12000,
          compactionRatio: 0.1,
          cancel: cancel,
          onEvent: events.add,
        );
        final done = expectLater(run, throwsStateError);
        if (hold != null) {
          await hold.future;
          await expectLater(session.steerAsync('interrupt'), throwsStateError);
          cancel.cancel();
        }
        await done;
        expect(rejected.isCompleted, true);
        expect(events.where((e) => e['type'] == type), isEmpty);
        expect(
          (await session.read()).events.where((e) => e['type'] == type),
          isEmpty,
        );
      });
    }
    test(
      'input receipt, stream events and budget notifications follow durable order',
      () async {
        final hold = Completer<void>(),
            release = Completer<void>(),
            entered = Completer<void>();
        final seen = <int>[];
        db.beforeCommit = (batch) async {
          if (batch.rows.any((r) => r['type'] == 'inputReceived')) {
            entered.complete();
            await release.future;
          }
        };
        final run = session.submit(
          'run',
          'work',
          null,
          (_) async => false,
          client: _Client(hold: hold),
          tokenBudget: 100000,
          onEvent: (e) {
            final seq = e['sequence'] as int;
            expect(db.data.values.single.rows[seq - 1]['type'], e['type']);
            seen.add(seq);
          },
        );
        await hold.future;
        var returned = false;
        final receipt = session.steerAsync('interrupt').then((row) {
          returned = true;
          return row;
        });
        await entered.future;
        expect(returned, false);
        release.complete();
        expect((await receipt)['type'], 'inputReceived');
        expect((await run).status, 'completed');
        expect(seen, orderedEquals(seen.toList()..sort()));
      },
    );
    test(
      'inspection uses the same custom schema and disabled builtins',
      () async {
        final tools = {
          'big': Tool((_) => {}, schema: {'description': 'w' * 30000}),
        };
        const disabled = {'ask_user', 'history_search'};
        final inspect = await session.inspectContext(
          4000,
          128,
          null,
          tools: tools,
          disabled: disabled,
        );
        expect(inspect['action'], 'reduce');
        final client = _Client();
        final outcome = await session.submit(
          'run',
          'work',
          null,
          (_) async => false,
          client: client,
          tools: tools,
          disabled: disabled,
          contextWindow: 4000,
          outputReserve: 128,
        );
        expect(outcome.status, 'paused');
        expect(client.calls, 0);
      },
    );
    test('a branch does not copy corrupt continuation data', () async {
      await session.submit(
        'run',
        'work',
        null,
        (_) async => false,
        client: _Client(),
      );
      final data = db.data.values.single;
      final event = data.rows.firstWhere((e) => e['type'] == 'modelResponded');
      expect(data.blobs, isNotEmpty);
      data.blobs[event['attemptId']] = [1];
      final child = await sessions.branch(id, event['sequence']);
      expect(db.data[(collection: 'sessions', id: child)]!.blobs, isEmpty);
    });
  });
}
