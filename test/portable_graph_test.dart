import 'dart:async';
import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleStore;
import 'graph_test.dart' show plan, policy;

class Effects implements GraphEffects {
  int calls = 0;
  @override
  Future<String> dispatch(GraphEffectRequest request) async {
    calls++;
    return 'receipt';
  }

  @override
  Future<String?> recover(GraphEffectRequest request) async => null;
}

void main() {
  test('parallel snapshot and worker journals reload in one query', () async {
    final db = ExampleStore();
    GraphStore graph() => GraphStore.stored(db, policy, {
      'read': (work) async => {'report': work.snapshot['proposal']!},
      'join': (work) async => {'out': work.inputs.values.join()},
    });
    final result = await graph().runPlan(
      'demo',
      plan(snapshot: true),
      sources: {
        'proposal': [65],
      },
    );
    expect(db.reads, 1);
    expect(result['aggregate'].last['value'], 'AA');
    db.reads = 0;
    expect(await graph().resume('demo'), result);
    expect(db.reads, 1);
    expect(db.owners, isEmpty);
  });
  test(
    'failed parallel publication replays worker answers and detects corrupt bytes',
    () async {
      final db = ExampleStore();
      var calls = 0;
      GraphStore graph() => GraphStore.stored(db, policy, {
        'read': (work) async {
          calls++;
          return {'report': work.task};
        },
        'join': (work) async => {'out': work.inputs.values.join()},
      });
      db.beforeCommit = (batch) async {
        if (batch.rows.any((r) => r['type'] == 'commit'))
          throw StateError('lost commit');
      };
      await expectLater(
        graph().runPlan('run', plan(snapshot: false)),
        throwsStateError,
      );
      db.beforeCommit = null;
      final result = await graph().resume('run');
      expect(calls, 2);
      expect(result['budget']['charged'], 3);
      db.data.values.single.blobs[result['digest']] = [1];
      await expectLater(graph().resume('run'), throwsFormatException);
      expect(db.owners, isEmpty);
    },
  );
  group('unqueryable effects', () {
    late ExampleStore db;
    late Effects effects;
    var workers = 0;
    setUp(() {
      db = ExampleStore();
      effects = Effects();
      workers = 0;
    });
    GraphStore graph() => GraphStore.stored(
      db,
      GraphPolicy(
        {
          'send': GraphRole(
            revision: '1',
            inputs: {},
            outputs: {
              'out': GraphPort('text', {'aggregate'}),
            },
            units: 1,
            effect: GraphEffectKind.unqueryable,
          ),
        },
        maxBudget: 2,
        maxParallel: 1,
      ),
      {
        'send': (work) async {
          workers++;
          return {'out': work.receipt!};
        },
      },
      effects: effects,
    );
    final manifest = <String, dynamic>{
      'version': 1,
      'parallel': 1,
      'budget': 2,
      'snapshot': <String, dynamic>{},
      'tasks': [
        {'id': 'a', 'role': 'send', 'inputs': <String, dynamic>{}},
      ],
      'aggregate': ['a.out'],
    };

    for (final type in [
      'graphCreated',
      'admit',
      'graphEffectDispatch',
      'graphEffectReceipt',
      'modelRequested',
      'publish',
    ]) {
      test(
        'blocked $type retains the original owner and hides uncommitted state',
        () async {
          final entered = Completer<void>(), release = Completer<void>();
          db.beforeCommit = (batch) async {
            if (batch.rows.any((r) => r['type'] == type)) {
              entered.complete();
              await release.future;
            }
          };
          final result = graph().runPlan('run', manifest);
          await entered.future;
          try {
            expect(db.reads, 1);
            await expectLater(
              graph().resume('run'),
              throwsA(isA<SessionBusy>()),
            );
            expect(
              effects.calls,
              ['graphCreated', 'admit', 'graphEffectDispatch'].contains(type)
                  ? 0
                  : 1,
            );
            expect(workers, type == 'publish' ? 1 : 0);
            expect(
              db.data.values
                  .expand((d) => d.rows)
                  .any((r) => r['type'] == type),
              false,
            );
          } finally {
            release.complete();
          }
          expect((await result)['state'], 'completed');
          expect(db.owners, isEmpty);
        },
      );
    }
    for (final orphan in [true, false]) {
      test('lost receipt, orphan=$orphan', () async {
        db.beforeCommit = (batch) async {
          if (batch.rows.any((r) => r['type'] == 'graphEffectReceipt'))
            throw StateError('lost receipt');
        };
        await expectLater(graph().runPlan('run', manifest), throwsStateError);
        db.beforeCommit = null;
        final rows = db.data.values.single.rows;
        final worker = rows.firstWhere((e) => e['type'] == 'admit')['worker'];
        if (orphan) {
          final wrong = newId();
          for (final row in rows.where((r) => r['sessionId'] == worker)) {
            row['sessionId'] = wrong;
          }
          await expectLater(graph().resume('run'), throwsFormatException);
          expect(workers, 0);
        } else {
          final status = await graph().resume('run');
          expect(status['tasks']['a']['status'], 'effectUnresolved');
          await graph().resolve(
            'run',
            'a',
            status['tasks']['a']['key'],
            dispatch: 1,
            outcome: 'confirmed',
          );
          expect((await graph().resume('run'))['state'], 'completed');
        }
        expect(effects.calls, 1);
        expect(db.owners, isEmpty);
      });
    }
  });
  test('dispatch requires committed intent and resumes from receipt', () async {
    final db = ExampleStore(), effects = Effects();
    GraphStore graph() => GraphStore.stored(
      db,
      GraphPolicy(
        {
          'send': GraphRole(
            revision: '1',
            inputs: {},
            outputs: {
              'out': GraphPort('text', {'aggregate'}),
            },
            units: 1,
            effect: GraphEffectKind.keyed,
          ),
        },
        maxBudget: 2,
        maxParallel: 1,
      ),
      {
        'send': (work) async => {'out': work.receipt!},
      },
      effects: effects,
    );
    final manifest = <String, dynamic>{
      'version': 1,
      'parallel': 1,
      'budget': 2,
      'snapshot': <String, dynamic>{},
      'tasks': [
        {'id': 'a', 'role': 'send', 'inputs': <String, dynamic>{}},
      ],
      'aggregate': ['a.out'],
    };
    db.beforeCommit = (batch) async {
      if (batch.rows.any((e) => e['type'] == 'graphEffectDispatch'))
        throw StateError('failed commit');
    };
    await expectLater(graph().runPlan('fail', manifest), throwsStateError);
    expect(effects.calls, 0);
    db.beforeCommit = null;
    expect(
      (await graph().runPlan('ok', manifest, pauseAfterReceipt: 'a'))['state'],
      'incomplete',
    );
    expect((await graph().resume('ok'))['state'], 'completed');
    expect(effects.calls, 1);
    expect(db.owners, isEmpty);
  });
}
