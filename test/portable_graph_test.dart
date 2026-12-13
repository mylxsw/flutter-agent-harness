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
    expect(result['aggregate'].last['value'], 'AA');
    db.reads = 0;
    expect(await graph().resume('demo'), result);
    expect(db.reads, 1);
    expect(db.owners, isEmpty);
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
