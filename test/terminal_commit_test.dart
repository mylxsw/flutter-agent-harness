import 'dart:async';
import 'dart:convert';
import 'package:flutter_agent_harness/harness.dart';
import 'package:flutter_agent_harness/providers/anthropic.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleStore;

class _Model implements ModelClient {
  final requests = <List<Json>>[];
  bool tool = false;
  @override
  String get adapter => 'test';
  @override
  Stream<ModelDelta> stream(
    List<Json> messages,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    requests.add([...messages]);
    if (tool && requests.length == 1) {
      yield CallFragment(0, '{}', name: 'post', id: 'single');
      yield AttemptCompleted('toolUse', 'tool_use');
      return;
    }
    yield TextDelta('done');
    yield AttemptCompleted('endTurn', 'stop');
  }
}

void main() {
  late ExampleStore db;
  late DurableSession session;
  late _Model model;
  late DateTime now;
  setUp(() async {
    db = ExampleStore();
    final sessions = Sessions(db);
    session = DurableSession.stored(sessions.session(await sessions.create()));
    model = _Model();
    now = DateTime.utc(2040);
    addTearDown(session.close);
  });
  test(
    'deadline pauses an attempt and resumes a single logical call',
    () async {
      model.tool = true;
      var writes = 0;
      final tools = {
        'post': Tool((_) {
          writes++;
          return {'status': 'ok'};
        }, diff: (_) => 'post'),
      };
      final entered = Completer<void>(), release = Completer<void>();
      db.beforeCommit = (batch) async {
        if (batch.rows.any((r) => r['type'] == 'toolStarted')) {
          entered.complete();
          await release.future;
        }
      };
      Future<TurnOutcome> send(bool resume) => session.submit(
        newId(),
        resume ? '' : 'do work',
        null,
        (_) async => true,
        client: model,
        tools: tools,
        clock: () => now,
        deadline: now.add(const Duration(minutes: 1)),
        resume: resume,
      );
      final first = send(false);
      await entered.future;
      now = now.add(const Duration(minutes: 2));
      release.complete();
      expect((await first).status, 'paused');
      expect(writes, 0);
      final before = await session.read();
      expect(before.unresolved, isEmpty);
      expect(before.modelHistory().where((m) => m['role'] == 'tool'), isEmpty);
      db.beforeCommit = null;
      expect((await send(true)).status, 'completed');
      expect(writes, 1);
      expect(model.requests, hasLength(2));
      for (final messages in [
        model.requests.last,
        (await session.read()).modelHistory(),
      ]) {
        final call = messages
            .where((m) => m['calls'] != null)
            .single['calls']
            .single;
        final result = messages.singleWhere((m) => m['role'] == 'tool');
        expect(call['providerId'], 'single');
        expect(result['providerId'], 'single');
        expect(result['result']['status'], 'ok');
      }
    },
  );
  for (final pause in [true, false]) {
    test(
      'failed terminal append does not announce ${pause ? 'pause' : 'completion'}',
      () async {
        final notifications = <String>[];
        db.beforeCommit = (batch) async {
          if (batch.rows.any(
            (r) => r['type'] == (pause ? 'runPaused' : 'runFinished'),
          ))
            throw StateError('offline');
        };
        await expectLater(
          session.submit(
            'id',
            'run',
            null,
            (_) async => false,
            client: model,
            deadline: pause ? now : null,
            clock: () => now,
            hooks: SessionHooks(
              onTurnFinished: (e, _) => notifications.add(e['status']),
              onTaskStateChanged: (e, _) => notifications.add(e['status']),
            ),
          ),
          throwsStateError,
        );
        expect(notifications, ['running']);
      },
    );
  }
  test('failed input application does not send another remote count', () async {
    final entered = Completer<void>();
    final paths = <String>[];
    final client = AnthropicClient(
      'fixture',
      'fixture',
      (path, headers, body, stream, token) async* {
        paths.add(path);
        if (path.endsWith('count_tokens')) {
          yield {'input_tokens': 4};
          return;
        }
        entered.complete();
        await token.signal;
      },
      false,
      256,
    )..providerCounting = true;
    db.beforeCommit = (batch) async {
      if (batch.rows.any((r) => r['type'] == 'inputApplied'))
        throw StateError('application failed');
    };
    final run = session.submit(
      'req',
      'old',
      null,
      (_) async => false,
      client: client,
    );
    final done = expectLater(run, throwsStateError);
    await entered.future;
    await session.steerAsync('new input');
    await done;
    expect(paths, ['v1/messages/count_tokens', 'v1/messages']);
  });

  Future<void> seed() async {
    for (var i = 0; i < 4; i++) {
      await session.submit(
        'seed$i',
        'history $i ' * 300,
        null,
        (_) async => false,
        client: model,
      );
    }
  }

  for (final mode in ['cancel', 'deadline', 'count']) {
    test('compaction commit boundary $mode', () async {
      await seed();
      final calls = <String>[];
      final cancel = Cancellation();
      final client = AnthropicClient(
        'fixture',
        'fixture',
        (path, headers, body, stream, token) async* {
          calls.add(path);
          yield {
            'type': 'message',
            'stop_reason': 'end_turn',
            'content': [
              {
                'type': 'text',
                'text': jsonEncode({
                  'goal': 'short',
                  'progress': [],
                  'decisions': [],
                  'files': [],
                  'openItems': [],
                  'notes': 'ok',
                }),
              },
            ],
          };
        },
        false,
        256,
      )..providerCounting = true;
      db.beforeCommit = (batch) async {
        if (batch.rows.any((r) => r['type'] == 'compactionCommitted') &&
            mode == 'count')
          throw StateError('commit rejected');
        if (batch.rows.any(
          (r) => r['type'] == 'modelRequested' && r['purpose'] == 'compaction',
        )) {
          await Future<void>.delayed(Duration.zero);
          if (mode == 'cancel') cancel.cancel();
          if (mode == 'deadline') now = now.add(const Duration(minutes: 2));
        }
      };
      final run = session.submit(
        'compact',
        'work',
        null,
        (_) async => false,
        client: client,
        compactionRatio: 0.1,
        outputReserve: 128,
        contextWindow: 12000,
        tokenBudget: 100000,
        clock: () => now,
        deadline: now.add(const Duration(minutes: 1)),
        cancel: cancel,
      );
      if (mode == 'count') {
        await expectLater(run, throwsStateError);
        expect(calls, ['v1/messages']);
      } else {
        expect((await run).status, mode == 'cancel' ? 'cancelled' : 'paused');
        expect(calls, isEmpty);
        final rows = (await session.read()).events;
        final start = rows.singleWhere((e) => e['type'] == 'compactionStarted');
        expect(
          rows.singleWhere(
            (e) => e['type'] == 'compactionFailed',
          )['compactionId'],
          start['compactionId'],
        );
        final attempt = rows.singleWhere(
          (e) => e['type'] == 'modelAttemptAborted',
        )['attemptId'];
        expect(
          rows
              .where((e) => e['reservationId'] == attempt)
              .map((e) => e['type']),
          ['budgetReserved', 'budgetReleased'],
        );
      }
    });
  }
}
