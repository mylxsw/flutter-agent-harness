import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/graph.dart';
import 'package:flutter_agent_harness/graph_io.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

final policy = GraphPolicy(
  {
    'read': GraphRole(
      revision: '1',
      inputs: {},
      outputs: {
        'report': GraphPort('text', {'join', 'aggregate'}),
      },
      readsSnapshot: true,
      units: 1,
    ),
    'join': GraphRole(
      revision: '1',
      inputs: {'first': 'text', 'second': 'text'},
      outputs: {
        'out': GraphPort('summary', {'write', 'aggregate'}),
      },
      units: 1,
    ),
    'write': GraphRole(
      revision: '1',
      inputs: {'source': 'summary'},
      outputs: {
        'out': GraphPort('summary', {'aggregate'}),
      },
      writes: {'report.txt': 'out', 'notes.txt': 'out'},
      units: 1,
    ),
  },
  maxBudget: 10,
  maxParallel: 4,
);

Json plan({
  int budget = 8,
  bool writers = false,
  String target = 'report.txt',
}) => {
  'version': 1,
  'budget': budget,
  'parallel': 2,
  'snapshot': {'proposal': 'proposal.txt'},
  'tasks': [
    for (final id in ['a', 'b'])
      {
        'id': id,
        'role': 'read',
        'inputs': <String, dynamic>{},
        'snapshot': ['proposal'],
      },
    {
      'id': 'join',
      'role': 'join',
      'inputs': {'first': 'a.report', 'second': 'b.report'},
    },
    if (writers)
      for (final (id, path) in [('w1', 'report.txt'), ('w2', target)])
        {
          'id': id,
          'role': 'write',
          'inputs': {'source': 'join.out'},
          'writes': {path: 'out'},
        },
  ],
  'aggregate': writers
      ? ['w1.out', 'w2.out']
      : ['a.report', 'b.report', 'join.out'],
};

void main() {
  late Directory root, store;
  late File manifest, proposal;
  late List<GraphWork> calls;
  late Map<String, GraphWorker> workers;

  setUp(() {
    root = Directory.systemTemp.createTempSync('harness-graph-');
    store = Directory(p.join(root.path, 'store'));
    manifest = File(p.join(root.path, 'manifest.json'));
    proposal = File(p.join(root.path, 'proposal.txt'))
      ..writeAsStringSync('original');
    calls = [];
    workers = {
      'read': (work) async {
        calls.add(work);
        return {'report': '${work.task}:${work.snapshot['proposal']}'};
      },
      'join': (work) async {
        calls.add(work);
        return {'out': work.inputs.values.join('|')};
      },
      'write': (work) async {
        calls.add(work);
        return {'out': '${work.task}:${work.inputs['source']}'};
      },
    };
  });

  tearDown(() => root.deleteSync(recursive: true));

  Future<Json> run(Json json, {GraphCheckpoint? checkpoint}) {
    manifest.writeAsStringSync(graphJson(json));
    return GraphStore(
      store,
      policy,
      workers,
      checkpoint: checkpoint,
    ).run('run', manifest);
  }

  Directory journal() => Directory(p.join(store.path, 'run'));

  test('validates every task and port before creating the store', () async {
    final invalid = plan(writers: true);
    (invalid['tasks'] as List).last['role'] = 'admin';
    await expectLater(run(invalid), throwsFormatException);
    expect(calls, isEmpty);
    expect(store.existsSync(), isFalse);

    final cycle = {
      'version': 1,
      'budget': 2,
      'parallel': 1,
      'snapshot': <String, dynamic>{},
      'tasks': [
        {
          'id': 'a',
          'role': 'loop',
          'inputs': {'in': 'b.out'},
        },
        {
          'id': 'b',
          'role': 'loop',
          'inputs': {'in': 'a.out'},
        },
      ],
      'aggregate': ['a.out'],
    };
    expect(
      () => GraphPlan.validate(
        cycle,
        GraphPolicy(
          {
            'loop': GraphRole(
              revision: '1',
              inputs: {'in': 'text'},
              outputs: {
                'out': GraphPort('text', {'loop', 'aggregate'}),
              },
              units: 1,
            ),
          },
          maxBudget: 10,
          maxParallel: 4,
        ),
      ),
      throwsFormatException,
    );

    final forbidden = plan(writers: true);
    forbidden['tasks'].last['inputs'] = {'source': 'a.report'};
    await expectLater(run(forbidden), throwsFormatException);
    final aggregate = plan(writers: true);
    aggregate['aggregate'] = ['join.out', 'a.report', 'a.report'];
    await expectLater(run(aggregate), throwsFormatException);
    final badWrite = plan(writers: true, target: 'unapproved.txt');
    await expectLater(run(badWrite), throwsFormatException);
    final traversal = plan()..['snapshot'] = {'proposal': '../outside'};
    await expectLater(run(traversal), throwsFormatException);
    expect(store.existsSync(), isFalse);
  });

  test('rejects a symlink snapshot source before creating a run', () async {
    final link = Link(p.join(root.path, 'alias'));
    try {
      link.createSync(proposal.path);
    } on FileSystemException {
      if (Platform.isWindows) {
        markTestSkipped('Symlink creation requires privileges on Windows');
        return;
      }
      rethrow;
    }
    await expectLater(
      run(plan()..['snapshot'] = {'proposal': 'alias'}),
      throwsFormatException,
    );
    expect(store.existsSync(), isFalse);
  });

  test(
    'scopes inputs, snapshots immutable bytes and publishes in manifest order',
    () async {
      final release = Completer<void>();
      final read = workers['read']!;
      workers['read'] = (work) async {
        if (work.task == 'a') await release.future;
        expect(
          () => work.snapshot['proposal'] = 'changed',
          throwsUnsupportedError,
        );
        expect(work.inputs, isEmpty);
        return read(work);
      };
      final result = await run(
        plan(),
        checkpoint: (point, task) async {
          if (point == 'afterCommit' && task == 'b') {
            proposal.writeAsStringSync('after capture');
            release.complete();
          }
        },
      );
      expect(calls.map((work) => work.task), ['b', 'a', 'join']);
      expect(calls[0].session, isNot(calls[1].session));
      expect(calls[0].snapshotDigest, calls[1].snapshotDigest);
      expect(calls[2].snapshot, isEmpty);
      expect(calls[2].inputs, {'first': 'a:original', 'second': 'b:original'});
      expect(result['aggregate'].map((item) => item['task']), [
        'a',
        'b',
        'join',
      ]);
      final rows = Session.history(journal());
      expect(
        rows.where((row) => row['type'] == 'commit').map((row) => row['task']),
        ['b', 'a', 'join'],
      );
      final replay = await GraphStore(store, policy, workers).resume('run');
      expect(replay['digest'], result['digest']);
      expect(calls, hasLength(3));
      expect(
        Session.history(journal()).where((r) => r['type'] == 'publish'),
        hasLength(1),
      );
    },
  );

  test(
    'captures shared budget before dispatch and retains holds across a pause',
    () async {
      final result = await run(
        plan(budget: 1),
        checkpoint: (point, task) async {
          if (point == 'afterChild') throw const GraphPause();
        },
      );
      expect(result['budget'], {'limit': 1, 'charged': 0, 'reserved': 1});
      expect(result['tasks']['b']['status'], 'budget');
      expect(calls.map((work) => work.task), ['a']);
      final resumed = await GraphStore(store, policy, workers).resume('run');
      expect(resumed['budget'], {'limit': 1, 'charged': 1, 'reserved': 0});
      expect(resumed['tasks']['b']['status'], 'budget');
      expect(calls, hasLength(1));
    },
  );

  test(
    'retries preserve original write bases after a competing commit',
    () async {
      final write = workers['write']!;
      workers['write'] = (work) async {
        if (work.task == 'w2' && work.attempt == 1)
          throw const FormatException('incomplete');
        return write(work);
      };
      final first = await run(plan(writers: true));
      expect(first['tasks']['w1']['status'], 'committed');
      expect(first['tasks']['w2']['status'], 'failed');
      final resumed = await GraphStore(store, policy, workers).resume('run');
      expect(resumed['tasks']['w2']['status'], 'conflict');
      expect(
        resumed['tasks']['w2']['targets']['report.txt']['expected'],
        isNull,
      );
      expect(resumed['versions'], first['versions']);
    },
  );

  test('uses the pinned role policy on recovery', () async {
    await run(plan());
    final changed = GraphPolicy(policy.roles, maxBudget: 10, maxParallel: 3);
    await expectLater(
      GraphStore(store, changed, workers).resume('run'),
      throwsFormatException,
    );
    expect(calls, hasLength(3));
  });

  test(
    'task output must match declared ports and retries have fresh context',
    () async {
      final read = workers['read']!;
      workers['read'] = (work) async {
        if (work.task == 'a' && work.attempt == 1) {
          calls.add(work);
          return {'report': 'approved', 'sibling-report': 'forged'};
        }
        return read(work);
      };
      final first = await run(plan());
      expect(first['tasks']['a']['status'], 'failed');
      expect(first['tasks']['join']['status'], 'pending');
      final second = await GraphStore(store, policy, workers).resume('run');
      expect(second['state'], 'completed');
      expect(second['budget'], {'limit': 8, 'charged': 4, 'reserved': 0});
      final [before, after] = calls.where((work) => work.task == 'a').toList();
      expect(after.session, before.session);
      expect(after.attempt, 2);
      expect(after.inputs, before.inputs);
      expect(calls.where((work) => work.task == 'b'), hasLength(1));
    },
  );

  test('overlap retains both proposals and disjoint writes compose', () async {
    final initial = await run(plan(writers: true));
    final tasks = initial['tasks'] as Json;
    expect(tasks['w1']['status'], 'committed');
    expect(tasks['w2']['status'], 'conflict');
    final digest = initial['versions']['report.txt'];
    expect(tasks['w2']['targets']['report.txt']['current'], digest);
    expect(tasks['w2']['targets']['report.txt']['proposed'], isNot(digest));
    expect(initial['digest'], isNull);
    final runner = GraphStore(store, policy, workers);
    expect((await runner.resume('run'))['versions'], {'report.txt': digest});
    expect(calls.where((work) => work.role == 'write'), hasLength(2));

    manifest.writeAsStringSync(
      graphJson(plan(writers: true, target: 'notes.txt')),
    );
    final disjoint = await runner.run('disjoint', manifest);
    expect(disjoint['state'], 'completed');
    expect(
      (disjoint['versions'] as Json).keys,
      unorderedEquals(['report.txt', 'notes.txt']),
    );
  });

  test(
    'rejects run concurrency and does not expose an uncommitted blob',
    () async {
      final staged = Completer<void>(), release = Completer<void>();
      final running = run(
        plan(),
        checkpoint: (point, task) async {
          if (point == 'afterBlob' && task == 'a') {
            staged.complete();
            await release.future;
            throw const GraphPause();
          }
        },
      );
      await staged.future;
      try {
        await expectLater(
          GraphStore(store, policy, workers).resume('run'),
          throwsA(isA<SessionBusy>()),
        );
      } finally {
        release.complete();
      }
      final first = await running;
      expect(first['tasks']['a']['outputs'], isNull);
      expect(first['tasks']['join']['status'], 'pending');
      final resumed = await GraphStore(store, policy, workers).resume('run');
      expect(resumed['state'], 'completed');
      expect(calls.where((work) => work.task == 'a'), hasLength(1));
    },
  );

  test(
    'trims a torn tail and detects tampered published artifact bytes',
    () async {
      final first = await run(plan());
      final file = File(p.join(journal().path, 'events.jsonl'));
      final valid = file.lengthSync();
      file.writeAsBytesSync([123, 0xc3], mode: FileMode.append);
      final runner = GraphStore(store, policy, workers);
      expect((await runner.resume('run'))['digest'], first['digest']);
      expect(file.lengthSync(), valid);
      final digest = first['tasks']['a']['outputs']['report']['digest'];
      File(
        p.join(journal().path, 'blobs', digest),
      ).writeAsStringSync('tampered');
      await expectLater(runner.resume('run'), throwsFormatException);
      expect(calls, hasLength(3));
    },
  );

  test(
    'folds exact duplicate results and rejects forged provenance and digest changes',
    () {
      final graph = GraphPlan.validate(plan(), policy);
      final state = GraphState(graph, 'generation');
      final admission = {
        'type': 'admit',
        'task': 'a',
        'worker': 'a' * 32,
        'attempt': 1,
        'bases': <String, dynamic>{},
      };
      state.apply(admission);
      state.apply(admission);
      final artifact = GraphArtifact(
        'generation',
        'a',
        'a' * 32,
        'report',
        'text',
        graphDigest(utf8.encode('a')),
        1,
      ).record;
      Json commit(Json record) => {
        'type': 'commit',
        'task': 'a',
        'attempt': 1,
        'outputs': {'report': record},
      };
      expect(
        () => state.apply(commit({...artifact, 'session': 'b' * 32})),
        throwsFormatException,
      );
      state.apply(commit(artifact));
      state.apply(commit(artifact));
      expect(
        () => state.apply(commit({...artifact, 'digest': 'b' * 64})),
        throwsFormatException,
      );
      expect(state.commits, hasLength(1));
      expect(state.allocated, 1);
      expect(state.reserved, 0);
    },
  );
}
