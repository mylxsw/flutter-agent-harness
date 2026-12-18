import 'dart:io';

import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';

final _policy = GraphPolicy(
  {
    for (final role in ['plain', 'external', 'keyed'])
      role: GraphRole(
        revision: '1',
        inputs: {},
        outputs: {
          'out': GraphPort('text', {'aggregate'}),
        },
        units: 1,
        effect: switch (role) {
          'external' => GraphEffectKind.unqueryable,
          'keyed' => GraphEffectKind.keyed,
          _ => null,
        },
      ),
  },
  maxBudget: 30,
  maxParallel: 2,
);

Json _step(String id, String role, [Json? strategy]) => {
  'id': id,
  'role': role,
  'inputs': <String, String>{},
  if (strategy != null) 'strategy': strategy,
};

Json _plan(List<Json> tasks) => {
  'version': 2,
  'strategy': 'workflow',
  'deadlineMs': 5000,
  'budget': 24,
  'parallel': 2,
  'snapshot': <String, String>{},
  'tasks': tasks,
  'aggregate': ['${tasks.last['id']}.out'],
};

class _Effect implements GraphEffects {
  int calls = 0;
  bool loseReceipt = false, canRecover = false;
  @override
  Future<String?> recover(GraphEffectRequest request) async =>
      canRecover ? 'receipt' : null;

  @override
  Future<String> dispatch(GraphEffectRequest request) async {
    calls++;
    if (loseReceipt) throw const FileSystemException('Reply lost');
    return 'receipt';
  }
}

void main() {
  late Directory store;
  late _Effect effect;
  late int workers;
  late DateTime deadline;
  setUp(() {
    store = Directory.systemTemp.createTempSync('strategy-boundary-');
    effect = _Effect();
    workers = 0;
  });
  tearDown(() => store.deleteSync(recursive: true));

  GraphStore graph({GraphCheckpoint? point, StrategyAuthority? authority}) =>
      GraphStore(
        store,
        _policy,
        {
          for (final role in _policy.roles.keys)
            role: (_) async {
              workers++;
              return {'out': 'complete'};
            },
        },
        effects: effect,
        checkpoint: point,
        strategyAuthority: authority,
        onProgress: (status) {
          deadline = DateTime.parse(status['deadline'] as String);
        },
      );

  Future<void> expire() async {
    await Future<void>.delayed(
      deadline.difference(DateTime.now()) + const Duration(milliseconds: 20),
    );
  }

  for (final expireAtBoundary in [false, true]) {
    test(
      'dispatch intent stops before adapter call (deadline=$expireAtBoundary)',
      () async {
        final signal = Cancellation();
        final result =
            await graph(
              point: (point, _) async {
                if (point != 'afterDispatchIntent') return;
                if (expireAtBoundary) {
                  await expire();
                } else {
                  signal.cancel();
                }
              },
            ).runPlan(
              'run',
              _plan([_step('effect', 'external')])..['deadlineMs'] = 1000,
              cancellation: signal,
            );
        expect(effect.calls, 0);
        expect(result['tasks']['effect']['skippedDispatches'], 1);
        final reopen = graph();
        expect(
          (await reopen.status('run'))['tasks']['effect']['pendingDispatch'],
          isNull,
        );
        final resumed = await reopen.resume('run');
        expect(resumed['state'], expireAtBoundary ? 'incomplete' : 'completed');
        expect(effect.calls, expireAtBoundary ? 0 : 1);
        await reopen.resume('run');
        expect(effect.calls, expireAtBoundary ? 0 : 1);
      },
    );
  }

  test(
    'skipping a keyed retry preserves the older uncertain dispatch',
    () async {
      effect.loseReceipt = true;
      final first = await graph().runPlan(
        'run',
        _plan([_step('effect', 'keyed')]),
      );
      expect(first['tasks']['effect']['pendingDispatch'], 1);
      final signal = Cancellation();
      final skipped = await graph(
        point: (point, _) async {
          if (point == 'afterDispatchIntent') signal.cancel();
        },
      ).resume('run', cancellation: signal);
      expect(skipped['tasks']['effect']['pendingDispatch'], 1);
      expect(skipped['tasks']['effect']['skippedDispatches'], 1);
      expect(effect.calls, 1);
      effect.canRecover = true;
      expect((await graph().resume('run'))['state'], 'completed');
      expect(effect.calls, 1);
    },
  );

  for (final boundary in ['afterBlob', 'beforePublication']) {
    test(
      'cancellation at $boundary preserves the answer and effect receipt',
      () async {
        final signal = Cancellation();
        final result =
            await graph(
              point: (point, _) async {
                if (point == boundary) signal.cancel();
              },
            ).runPlan(
              'run',
              _plan([_step('effect', 'external')]),
              cancellation: signal,
            );
        expect(result['state'], 'incomplete');
        expect(
          result['tasks']['effect']['status'],
          boundary == 'afterBlob' ? 'cancelled' : 'committed',
        );
        expect((await graph().resume('run'))['state'], 'completed');
        expect(workers, 1);
        expect(effect.calls, 1);
      },
    );
  }

  test('reopen after last commit and deadline cannot publish', () async {
    await expectLater(
      graph(
        point: (point, _) async {
          if (point == 'afterCommit') throw StateError('Simulated crash');
        },
      ).runPlan(
        'run',
        _plan([_step('effect', 'external')])..['deadlineMs'] = 1000,
      ),
      throwsStateError,
    );
    await expire();
    final result = await graph().resume('run');
    expect(result['state'], 'incomplete');
    expect(result['stopReason'], 'deadline');
    expect(result['tasks']['effect']['status'], 'committed');
    expect(result['aggregate'], isNull);
    expect(workers, 1);
    expect(effect.calls, 1);
  });

  test(
    'reopen and reconcile after permanently deleting the reviewer',
    () async {
      effect.loseReceipt = true;
      final authority = StrategyAuthority(
        {'worker': '1', 'reviewer': '1'},
        (request) async => switch (request.phase) {
          'discover' => {'action': 'claim'},
          'work' => {
            'action': 'submit',
            'outputs': {'out': 'draft'},
          },
          _ => throw ToolFailure('revoked'),
        },
      );
      final plan = _plan([
        _step('team', 'plain', {
          'mode': 'team',
          'members': ['worker'],
          'reviewer': 'reviewer',
        }),
        _step('effect', 'external'),
      ]);
      await graph(authority: authority).runPlan('run', plan);
      final reopened = graph(
        authority: StrategyAuthority({
          'worker': '1',
        }, (_) async => throw StateError('Unexpected execution')),
      );
      final status = await reopened.status('run');
      final effectStatus = status['tasks']['effect'] as Json;
      expect(effectStatus['status'], 'effectUnresolved');
      final resolved = await reopened.resolve(
        'run',
        'effect',
        effectStatus['key'] as String,
        dispatch: 1,
        outcome: 'operator receipt',
      );
      expect(resolved['tasks']['effect']['receiptSource'], 'operator');
      final resumed = await reopened.resume('run');
      expect(resumed['tasks']['team']['status'], 'revoked');
      expect(resumed['tasks']['effect']['status'], 'committed');
      expect(effect.calls, 1);
    },
  );
}
