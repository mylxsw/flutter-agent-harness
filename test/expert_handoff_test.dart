import 'dart:async';

import 'package:flutter_agent_harness/harness.dart';
import 'package:flutter_agent_harness/runtime.dart'
    show EffectOutcomeUnknown, Json, Tool;
import 'package:test/test.dart';

import '../example/portable.dart' show ExampleStore;

const workspace = 'tenant/conversation';
const limits = (
  maxTurns: null,
  tokenBudget: null,
  costLimit: null,
  deadline: null,
);

final class RecordingModel implements ModelClient {
  RecordingModel(this.name, this.received, {this.beforeResponse, this.tool});
  final String name;
  final List<(String, List<Json>)> received;
  final FutureOr<void> Function()? beforeResponse;
  final String? tool;

  @override
  String get adapter => 'fixture';

  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    received.add((name, List.of(history)));
    await beforeResponse?.call();
    yield UsageReported({'inputTokens': 150, 'outputTokens': 0});
    if (tool != null && !history.any((row) => row['role'] == 'tool')) {
      yield CallFragment(0, '{}', name: tool, id: 'fixture-tool');
      yield AttemptCompleted('toolUse', 'tools');
    } else {
      yield TextDelta('Response from $name');
      yield AttemptCompleted('endTurn', 'answer');
    }
  }
}

AgentBinding member(RecordingModel client, {void Function()? check}) =>
    AgentDefinition(
      name: client.name,
      model: 'fixture/${client.name}',
      instructions: 'Handle this request.',
      tools: client.tool == null ? [] : [client.tool!],
      createClient: (_, _, _) => client,
    ).bind(workspace: workspace, checkAuthority: check);

Future<TurnOutcome> submit(DurableSession session, String id, String text) =>
    session.submit(id, text, null, (_) async => false, outputReserve: 8);

ExpertHandoff router(
  DurableSession primary,
  Sessions sessions,
  AgentBinding expert,
) => ExpertHandoff.stored(
  primary,
  ExpertRoutes({
    'editor': ['edit'],
    'other': ['other', 'either'],
    'primary': ['back'],
    'editor2': ['either'],
  }),
  (name) => name == 'editor' ? expert : throw StateError('Unconfigured expert'),
  sessions,
);

void main() {
  test(
    'isolates context and consumes requests once through return and reopen',
    () async {
      final sessions = Sessions(ExampleStore());
      final received = <(String, List<Json>)>[];
      final root = member(RecordingModel('primary', received));
      final expert = member(RecordingModel('editor', received));
      final id = await sessions.create(workspace: workspace, agent: root);
      DurableSession open() =>
          DurableSession.stored(sessions.session(id), agent: root);
      var primary = open();
      var handoff = router(primary, sessions, expert);
      Future<TurnOutcome?> send(String request, String message) =>
          handoff.dispatch(
            request,
            message,
            limits: limits,
            run: (session, _) => submit(session, request, message),
          );

      expect(await send('one', 'Private primary context'), isNull);
      expect(
        (await submit(primary, 'one', 'Private primary context')).status,
        'completed',
      );
      await expectLater(
        send('ambiguous', 'either: choose'),
        throwsFormatException,
      );
      final cancelled = Cancellation()..cancel();
      expect(
        (await handoff.dispatch(
          'cancelled',
          'edit: stop',
          limits: limits,
          cancel: cancelled,
          run: (_, _) => throw StateError('Must not run'),
        ))?.status,
        'cancelled',
      );
      expect(await handoff.owner(), isNull);
      expect(
        (await send('two', 'edit: sentence'))?.answer,
        'Response from editor',
      );
      expect(await handoff.owner(), 'editor');
      await primary.close();
      primary = open();
      handoff = router(primary, sessions, expert);
      expect(
        (await send('three', 'back: followup'))?.answer,
        'Response from editor',
      );
      expect(received[2].$2.toString(), contains('edit: sentence'));
      expect(
        received[2].$2.toString(),
        isNot(contains('Private primary context')),
      );
      expect((await send('three', 'back: followup'))?.duplicate, isTrue);
      await handoff.returnToPrimary();
      expect((await send('three', 'back: followup'))?.duplicate, isTrue);
      await expectLater(send('three', 'back: changed'), throwsFormatException);
      expect(await send('four', 'continue'), isNull);
      expect((await submit(primary, 'four', 'continue')).status, 'completed');
      expect((await submit(primary, 'four', 'continue')).duplicate, isTrue);
      expect(received.map((entry) => entry.$1), [
        'primary',
        'editor',
        'editor',
        'primary',
      ]);
      expect(received.last.$2.toString(), isNot(contains('edit: sentence')));
      await primary.close();
    },
  );

  test('serializes admission and abandons a lost pre-start receipt', () async {
    final sessions = Sessions(ExampleStore());
    final received = <(String, List<Json>)>[];
    final root = member(RecordingModel('primary', received));
    final expert = member(RecordingModel('editor', received));
    final id = await sessions.create(workspace: workspace, agent: root);
    DurableSession open() =>
        DurableSession.stored(sessions.session(id), agent: root);
    var primary = open();
    final admitted = Completer<void>();
    final loseWorker = Completer<void>();
    var handoff = router(primary, sessions, expert);
    final pending = handoff.dispatch(
      'lost',
      'edit: start',
      limits: limits,
      run: (_, _) async {
        admitted.complete();
        await loseWorker.future;
        throw StateError('Worker lost before runStarted');
      },
    );
    final failure = expectLater(pending, throwsStateError);
    await admitted.future;
    await expectLater(
      router(open(), sessions, expert).dispatch(
        'lost',
        'edit: start',
        limits: limits,
        run: (_, _) => throw StateError('Concurrent dispatch must not run'),
      ),
      throwsA(isA<SessionBusy>()),
    );
    loseWorker.complete();
    await failure;
    await primary.close();
    primary = open();
    handoff = router(primary, sessions, expert);
    expect(await handoff.owner(), 'editor');
    expect(
      (await handoff.dispatch(
        'next',
        'continue',
        limits: limits,
        run: (session, _) => submit(session, 'next', 'continue'),
      ))?.status,
      'completed',
    );
    await expectLater(
      handoff.dispatch(
        'lost',
        'edit: start',
        limits: limits,
        run: (_, _) => throw StateError('Abandoned dispatch must not run'),
      ),
      throwsStateError,
    );
    expect(received, hasLength(1));
    await primary.close();
  });

  test(
    'an authorized primary cancels a revoked expert approval checkpoint',
    () async {
      final storage = ExampleStore();
      final sessions = Sessions(storage);
      final received = <(String, List<Json>)>[];
      var expertAuthorized = true;
      final expert = member(
        RecordingModel('editor', received, tool: 'publish'),
        check: () {
          if (!expertAuthorized) throw StateError('Expert revoked');
        },
      );
      final root = member(RecordingModel('primary', received, tool: 'publish'));
      final id = await sessions.create(workspace: workspace, agent: root);
      DurableSession open() =>
          DurableSession.stored(sessions.session(id), agent: root);
      var primary = open();
      var handoff = router(primary, sessions, expert);
      var actions = 0;
      // Crash emulation at the durable approval commit. Preserve the flushed
      // prefix and drop all subsequent writes for that lease.
      var failed = false;
      storage.beforeCommit = (batch) async {
        if (failed) throw StateError('Fixture writer lost');
        if (batch.rows.any((row) => row['type'] == 'approvalRequested')) {
          failed = true;
          return;
        }
      };
      await expectLater(
        handoff.dispatch(
          'request',
          'edit: publish',
          limits: limits,
          run: (session, _) => session.submit(
            'request',
            'edit: publish',
            null,
            (_) async => true,
            tools: {
              'publish': Tool(
                (_) {
                  actions++;
                  return {};
                },
                meta: const ToolMeta(
                  'publish',
                  '1',
                  SideEffect.write,
                  resourceKind: 'capability',
                ),
                resolveCapability: (_) => CapabilityResource('publish', '1'),
              ),
            },
          ),
        ),
        throwsStateError,
      );
      storage.beforeCommit = null;
      expect(failed, isTrue);
      expect(actions, 0);
      await primary.close();
      expertAuthorized = false;
      primary = open();
      handoff = router(primary, sessions, expert);
      await expectLater(
        handoff.dispatch(
          'resume',
          '',
          resume: true,
          limits: limits,
          run: (_, _) => throw StateError('Must not run'),
        ),
        throwsStateError,
      );
      await handoff.returnToPrimary();
      expect(await handoff.owner(), isNull);
      final receipt = (await sessions.session(id).history()).singleWhere(
        (row) => row['type'] == 'expertHandoff',
      );
      final expertRows = await sessions
          .session(receipt['expertSession'])
          .history();
      expect(
        expertRows.lastWhere((row) => row['type'] == 'runFinished')['status'],
        'cancelled',
      );
      expect(expertRows.where((row) => row['type'] == 'toolStarted'), isEmpty);
      await expectLater(
        handoff.dispatch(
          'request',
          'edit: publish',
          limits: limits,
          run: (_, _) => throw StateError('Must not run'),
        ),
        throwsStateError,
      );
      expect(received, hasLength(1));
      expect(actions, 0);
      await primary.close();
    },
  );

  test(
    'primary revocation suppresses expert output and blocks execution',
    () async {
      for (final tool in <String?>[null, 'publish']) {
        final sessions = Sessions(ExampleStore());
        final received = <(String, List<Json>)>[];
        var rootAuthorized = true;
        final root = member(
          RecordingModel('primary', received, tool: tool),
          check: () {
            if (!rootAuthorized) throw StateError('Primary revoked');
          },
        );
        final expert = member(
          RecordingModel(
            'editor',
            received,
            tool: tool,
            beforeResponse: () {
              rootAuthorized = false;
            },
          ),
        );
        final primary = DurableSession.stored(
          sessions.session(
            await sessions.create(workspace: workspace, agent: root),
          ),
          agent: root,
        );
        final output = <Json>[];
        var writes = 0;
        final result = await router(primary, sessions, expert).dispatch(
          'request',
          'edit: task',
          limits: limits,
          run: (session, _) => session.submit(
            'request',
            'edit: task',
            null,
            (_) async => true,
            onDelta: output.add,
            tools: {
              if (tool != null)
                tool: Tool((_) {
                  writes++;
                  return {};
                }, meta: ToolMeta(tool, '1', SideEffect.write)),
            },
          ),
        );
        expect(result?.status, 'cancelled');
        expect(result?.answer, isNull);
        expect(output, isEmpty);
        expect(writes, 0);
        expect(received, hasLength(1));
        await primary.close();
      }
    },
  );

  test(
    'retains cumulative primary budget across followups and return',
    () async {
      final sessions = Sessions(ExampleStore());
      final received = <(String, List<Json>)>[];
      final root = member(RecordingModel('primary', received));
      final expert = member(RecordingModel('editor', received));
      final primary = DurableSession.stored(
        sessions.session(
          await sessions.create(workspace: workspace, agent: root),
        ),
        agent: root,
      );
      await primary.setBudget('budget', 450, null, null);
      expect((await submit(primary, 'p1', 'start')).status, 'completed');
      final handoff = router(primary, sessions, expert);
      for (final (id, text) in [('e1', 'edit: start'), ('e2', 'next')]) {
        expect(
          (await handoff.dispatch(
            id,
            text,
            limits: limits,
            run: (session, _) => submit(session, id, text),
          ))?.status,
          'completed',
        );
      }
      await handoff.returnToPrimary();
      expect((await submit(primary, 'blocked', 'next')).status, 'paused');
      expect(received.map((row) => row.$1), ['primary', 'editor', 'editor']);
      final settled = (await primary.read()).events.where(
        (row) => row['type'] == 'budgetSettled',
      );
      expect(
        settled.fold<int>(
          0,
          (sum, row) => sum + (row['actual']['tokens'] as int),
        ),
        450,
      );
      await primary.close();
    },
  );

  for (final capped in [false, true]) {
    test(
      'cost admission rejects missing and incompatible rates (session cap: $capped)',
      () async {
        final sessions = Sessions(ExampleStore());
        final received = <(String, List<Json>)>[];
        final primary = DurableSession.stored(
          sessions.session(await sessions.create(workspace: workspace)),
        );
        addTearDown(primary.close);
        if (capped) {
          await primary.setBudget('cap', null, 1000, {'currency': 'USD'});
        }
        final route = router(
          primary,
          sessions,
          member(RecordingModel('editor', received)),
        );
        for (final quote in <Json?>[
          null,
          {'currency': 'EUR', 'inputPerMillion': 1, 'outputPerMillion': 1},
        ]) {
          final request = newId();
          await expectLater(
            route.dispatch(
              request,
              'edit: fixture',
              limits: (
                maxTurns: null,
                tokenBudget: null,
                costLimit: capped ? null : 1000,
                deadline: null,
              ),
              run: (session, _) => session.submit(
                request,
                'edit: fixture',
                null,
                (_) async => false,
                prices: quote,
                outputReserve: 8,
              ),
            ),
            throwsFormatException,
          );
        }
        expect(received, isEmpty);
      },
    );
  }

  test(
    'resume keeps the earliest deadline across legacy extensions and reopen',
    () async {
      final sessions = Sessions(ExampleStore());
      final received = <(String, List<Json>)>[];
      final expert = member(RecordingModel('editor', received));
      final id = await sessions.create(workspace: workspace);
      var primary = DurableSession.stored(sessions.session(id));
      var handoff = router(primary, sessions, expert);
      final d1 = DateTime.utc(2050);
      final d2 = d1.add(const Duration(hours: 1));
      final request = newId();
      final initial = await handoff.dispatch(
        request,
        'edit: deadline',
        limits: (maxTurns: null, tokenBudget: 0, costLimit: null, deadline: d1),
        run: (session, _) => session.submit(
          request,
          'edit: deadline',
          null,
          (_) async => false,
          clock: () => d1.subtract(const Duration(minutes: 1)),
          outputReserve: 8,
        ),
      );
      expect(initial?.status, 'paused');
      final activation = (await primary.read()).events.singleWhere(
        (row) => row['type'] == 'expertHandoff',
      );
      final repository = sessions.session(activation['expertSession']);
      final journal = await repository.open();
      journal.record({
        'type': 'budgetExtended',
        'runId': initial!.turnId,
        'deadline': d2.toIso8601String(),
        'requestId': 'old-resume',
      });
      await journal.close();
      await primary.close();
      primary = DurableSession.stored(sessions.session(id));
      handoff = router(primary, sessions, expert);
      for (var i = 0; i < 2; i++) {
        final retry = newId();
        final outcome = await handoff.dispatch(
          retry,
          '',
          resume: true,
          limits: (
            maxTurns: null,
            tokenBudget: null,
            costLimit: null,
            deadline: d2,
          ),
          run: (session, _) => session.submit(
            retry,
            '',
            null,
            (_) async => false,
            resume: true,
            clock: () => d1.add(const Duration(minutes: 1)),
          ),
        );
        expect(outcome?.answer, 'Deadline reached.');
      }
      expect(received, isEmpty);
      expect(
        (await repository.history()).where(
          (row) => row['type'] == 'budgetExtended',
        ),
        hasLength(1),
      );
      await primary.close();
    },
  );

  test(
    'resume rejects a legacy cost-bound checkpoint without prices',
    () async {
      final sessions = Sessions(ExampleStore());
      final received = <(String, List<Json>)>[];
      final expert = member(RecordingModel('editor', received));
      final id = await sessions.create(workspace: workspace);
      var primary = DurableSession.stored(sessions.session(id));
      var handoff = router(primary, sessions, expert);
      final admitted = await handoff.dispatch(
        'start',
        'edit: cost',
        limits: (
          maxTurns: null,
          tokenBudget: 0,
          costLimit: 1000,
          deadline: null,
        ),
        run: (session, _) => session.submit(
          'start',
          'edit: cost',
          null,
          (_) async => false,
          outputReserve: 8,
          prices: {
            'currency': 'USD',
            'inputPerMillion': 1,
            'outputPerMillion': 1,
          },
        ),
      );
      expect(admitted?.status, 'paused');
      final activation = (await primary.read()).events.singleWhere(
        (row) => row['type'] == 'expertHandoff',
      );
      final repository = sessions.session(activation['expertSession']);
      final journal = await repository.open();
      journal.record({
        'type': 'constraintsDeclared',
        'runId': admitted!.turnId,
        'costMicros': 1000,
      });
      await journal.close();
      await primary.close();
      primary = DurableSession.stored(sessions.session(id));
      handoff = router(primary, sessions, expert);
      for (final id in ['resume-one', 'resume-two']) {
        await expectLater(
          handoff.dispatch(
            id,
            '',
            resume: true,
            limits: limits,
            run: (session, _) => session.submit(
              id,
              '',
              null,
              (_) async => false,
              resume: true,
              prices: {
                'currency': 'USD',
                'inputPerMillion': 1,
                'outputPerMillion': 1,
              },
            ),
          ),
          throwsFormatException,
        );
      }
      expect(received, isEmpty);
      expect(
        (await repository.history()).where(
          (row) => row['type'] == 'runResumed',
        ),
        isEmpty,
      );
      await primary.close();
    },
  );

  test(
    'return retries after a failed root commit and fences the old session',
    () async {
      final storage = ExampleStore();
      final sessions = Sessions(storage);
      final received = <(String, List<Json>)>[];
      final expert = member(RecordingModel('editor', received));
      final id = await sessions.create(workspace: workspace);
      var primary = DurableSession.stored(sessions.session(id));
      var handoff = router(primary, sessions, expert);
      await primary.setBudget('meter', 1000, null, null);
      late DurableSession former;
      final result = await handoff.dispatch(
        'turn',
        'edit: once',
        limits: limits,
        run: (session, _) {
          former = session;
          return submit(session, 'turn', 'edit: once');
        },
      );
      expect(result?.status, 'completed');
      storage.beforeCommit = (batch) async {
        if (batch.rows.any((row) => row['type'] == 'expertReturned')) {
          throw StateError('fixture lost root commit');
        }
      };
      await expectLater(handoff.returnToPrimary(), throwsStateError);
      storage.beforeCommit = null;
      await primary.close();
      primary = DurableSession.stored(sessions.session(id));
      handoff = router(primary, sessions, expert);
      expect(await handoff.owner(), 'editor');
      await handoff.returnToPrimary();
      await handoff.returnToPrimary();
      expect(await handoff.owner(), isNull);
      final evidence = await sessions.session(id).history();
      expect(
        evidence.where((row) => row['type'] == 'expertReturned'),
        hasLength(1),
      );
      expect(
        evidence.where((row) => row['type'] == 'budgetSettled'),
        hasLength(1),
      );
      await expectLater(
        submit(former, 'late', 'cannot write'),
        throwsStateError,
      );
      expect(received, hasLength(1));
      await primary.close();
    },
  );

  test(
    'uncertain writes block return pending a verified operator receipt',
    () async {
      final sessions = Sessions(ExampleStore());
      final received = <(String, List<Json>)>[];
      final root = member(RecordingModel('primary', received, tool: 'publish'));
      var revoked = false;
      final expert = member(
        RecordingModel('editor', received, tool: 'publish'),
        check: () {
          if (revoked) throw StateError('revoked');
        },
      );
      final id = await sessions.create(workspace: workspace, agent: root);
      var primary = DurableSession.stored(sessions.session(id), agent: root);
      var handoff = router(primary, sessions, expert);
      var actions = 0;
      final result = await handoff.dispatch(
        'unknown',
        'edit: once',
        limits: limits,
        run: (session, _) => session.submit(
          'unknown',
          'edit: once',
          null,
          (_) async => true,
          tools: {
            'publish': Tool(
              (_) {
                actions++;
                throw const EffectOutcomeUnknown('lostResponse');
              },
              meta: const ToolMeta('publish', '1', SideEffect.write),
              resolveCapability: (_) => CapabilityResource('publish', '1'),
            ),
          },
        ),
      );
      expect(result?.status, 'failed');
      await primary.close();
      revoked = true;
      primary = DurableSession.stored(sessions.session(id), agent: root);
      handoff = router(primary, sessions, expert);
      final pending = (await handoff.pendingEffects()).single;
      expect(pending.capability, 'publish');
      await expectLater(
        handoff.returnToPrimary(),
        throwsA(
          isA<ExpertEffectPending>().having(
            (e) => e.call,
            'call',
            pending.call,
          ),
        ),
      );
      for (var retry = 0; retry < 2; retry++) {
        await handoff.acknowledgeEffect(
          pending.call,
          'operator-fixture',
          (scope, _, requested, _, effect) =>
              scope == workspace &&
              requested == pending.call &&
              effect.id == 'publish',
        );
      }
      expect(await handoff.pendingEffects(), isEmpty);
      final receipt = (await primary.read()).events.singleWhere(
        (row) => row['type'] == 'expertHandoff',
      );
      final child = await sessions.session(receipt['expertSession']).history();
      expect(
        child.where((row) => row['type'] == 'toolReconciled'),
        hasLength(1),
      );
      expect(received, hasLength(1));
      await handoff.returnToPrimary();
      expect(await handoff.owner(), isNull);
      expect(actions, 1);
      await primary.close();
    },
  );
}
