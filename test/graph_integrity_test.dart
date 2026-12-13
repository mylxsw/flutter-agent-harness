import 'dart:async';
import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleStore;
import 'portable_graph_test.dart' show Effects;
import 'graph_test.dart' show policy, plan;

class _Broken extends ExampleStore implements JournalLease {
  int releases = 0;
  @override
  Future<JournalLease> acquire(JournalKey key) async => this;
  @override
  JournalData get snapshot => throw StateError('no snapshot');
  @override
  Future<void> append(int expectedLength, JournalData batch) async =>
      fail('unexpected append');
  @override
  Future<void> release() async {
    releases++;
  }
}

void main() {
  late ExampleStore db;
  late Effects effects;
  late Completer<void> committed;
  late int workers;
  setUp(() {
    db = ExampleStore();
    effects = Effects();
    committed = Completer<void>();
    workers = 0;
  });
  GraphStore graph({GraphCheckpoint? intercept}) => GraphStore.stored(
    db,
    GraphPolicy(
      {
        for (final name in ['send', 'compute'])
          name: GraphRole(
            revision: '1',
            inputs: {},
            outputs: {
              'out': GraphPort('text', {'aggregate'}),
            },
            units: 1,
            effect: name == 'send' ? GraphEffectKind.unqueryable : null,
          ),
      },
      maxBudget: 2,
      maxParallel: 2,
    ),
    {
      for (final name in ['send', 'compute'])
        name: (work) async {
          workers++;
          return {'out': work.receipt ?? 'ok'};
        },
    },
    effects: effects,
    checkpoint:
        intercept ??
        (point, task) async {
          if (task == 'a' && point == 'beforeDispatch') await committed.future;
          if (task == 'b' && point == 'afterCommit') committed.complete();
        },
  );
  final manifest = <String, dynamic>{
    'version': 1,
    'parallel': 2,
    'budget': 2,
    'snapshot': <String, dynamic>{},
    'tasks': [
      for (final id in ['a', 'b'])
        {
          'id': id,
          'role': id == 'a' ? 'send' : 'compute',
          'inputs': <String, dynamic>{},
        },
    ],
    'aggregate': ['a.out', 'b.out'],
  };
  for (final type in ['unrelated', 'modelRequested', 'runStarted', null]) {
    test(
      'damaged dispatch type $type cannot retry an uncertain effect',
      () async {
        db.beforeCommit = (batch) async {
          if (batch.rows.any((r) => r['type'] == 'graphEffectReceipt'))
            throw StateError('lost receipt');
        };
        await expectLater(graph().runPlan('run', manifest), throwsStateError);
        db.beforeCommit = null;
        final row = db.data.values.single.rows.singleWhere(
          (r) => r['type'] == 'graphEffectDispatch',
        );
        row['type'] = type;
        await expectLater(graph().resume('run'), throwsFormatException);
        expect(effects.calls, 1);
        expect(workers, 1);
      },
    );
  }
  for (final point in ['afterChild', 'beforeWorkerFinish']) {
    test('invalid deferred answer at $point blocks earlier dispatch', () async {
      final run = graph(
        intercept: (stage, id) async {
          if ((id == 'a' && stage == 'beforeDispatch') ||
              (id == 'b' && stage == point))
            throw const GraphPause();
        },
      );
      await run.runPlan('run', {...manifest, 'parallel': 1});
      expect(effects.calls, 0);
      final rows = db.data.values.single.rows;
      final start = rows.singleWhere((r) => r['type'] == 'runStarted');
      final request = start['requestId'];
      start['requestId'] = 'wrong';
      final resume = graph(intercept: (_, _) async {});
      await expectLater(resume.resume('run'), throwsFormatException);
      expect(effects.calls, 0);
      expect(workers, 1);
      start['requestId'] = request;
      expect((await resume.resume('run'))['state'], 'completed');
      expect(effects.calls, 1);
      expect(workers, 2);
    });
  }
  test('snapshot getter failure releases lease exactly once', () async {
    final store = _Broken();
    await expectLater(
      GraphStore.stored(store, policy, {}).status('run'),
      throwsStateError,
    );
    expect(store.releases, 1);
  });
  test(
    'dispatch cannot be moved to another admitted worker after loss of receipt',
    () async {
      db.beforeCommit = (batch) async {
        if (batch.rows.any((r) => r['type'] == 'graphEffectReceipt'))
          throw StateError('lost');
      };
      await expectLater(graph().runPlan('run', manifest), throwsStateError);
      db.beforeCommit = null;
      expect(effects.calls, 1);
      final rows = db.data.values.single.rows;
      final other = rows.singleWhere(
        (r) => r['type'] == 'admit' && r['task'] == 'b',
      )['worker'];
      final dispatch = rows.singleWhere(
        (r) => r['type'] == 'graphEffectDispatch',
      );
      dispatch['sequence'] =
          rows.where((r) => r['sessionId'] == other).length + 1;
      dispatch['sessionId'] = other;
      await expectLater(graph().resume('run'), throwsFormatException);
      expect(effects.calls, 1);
      expect(workers, 1);
      expect(db.owners, isEmpty);
    },
  );
  for (final fault in [
    'header',
    'request',
    'input',
    'answer',
    'key',
    'kind',
    'event',
    'receipt',
    'finish',
  ]) {
    test(
      'reject committed worker with damaged $fault on status and resume',
      () async {
        await graph().runPlan('run', manifest);
        final rows = db.data.values.single.rows;
        final id = rows.singleWhere(
          (r) => r['type'] == 'admit' && r['task'] == 'a',
        )['worker'];
        final worker = rows.where((r) => r['sessionId'] == id);
        Json event(String type) => worker.singleWhere((r) => r['type'] == type);
        switch (fault) {
          case 'header':
            rows.removeWhere((r) => r['sessionId'] == id && r['sequence'] != 1);
          case 'request':
            event('runStarted')['requestId'] = 'other';
          case 'input':
            event('runStarted')['message'] = '{}';
          case 'answer':
            event('modelResponded')['text'] = event('runFinished')['answer'] =
                '{"out":"changed"}';
          case 'key':
            event('graphEffectDispatch')['key'] = 'other';
          case 'kind':
            event('graphEffectIntent')['effectKind'] = 'keyed';
          case 'event':
            event('graphEffectDispatch')['type'] = 'graphEffectInvalid';
          case 'receipt':
            event('graphEffectReceipt')['type'] = 'unrelated';
          case 'finish':
            rows.remove(event('runFinished'));
        }
        await expectLater(graph().status('run'), throwsFormatException);
        await expectLater(graph().resume('run'), throwsFormatException);
        expect(effects.calls, 1);
        expect(workers, 2);
        expect(db.owners, isEmpty);
      },
    );
  }
  test('conflicting outputs also require the committed answer', () async {
    final graph = GraphStore.stored(db, policy, {
      'read': (work) async => {'report': 'a'},
      'join': (work) async => {'out': 'both'},
      'write': (work) async => {'out': work.task},
    });
    await graph.runPlan('run', plan(snapshot: false, writers: true));
    final rows = db.data.values.single.rows;
    final task = rows.singleWhere((r) => r['type'] == 'conflict')['task'];
    final id = rows.singleWhere(
      (r) => r['task'] == task && r['type'] == 'admit',
    )['worker'];
    rows.removeWhere((r) => r['sessionId'] == id && r['sequence'] > 1);
    await expectLater(graph.resume('run'), throwsFormatException);
  });
}
