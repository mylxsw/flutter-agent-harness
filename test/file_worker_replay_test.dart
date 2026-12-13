import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';
import 'portable_graph_test.dart' show Effects;

void main() {
  late Directory root;
  late Effects effects;
  late int calls;
  setUp(() {
    root = Directory.systemTemp.createTempSync();
    addTearDown(() => root.deleteSync(recursive: true));
    effects = Effects();
    calls = 0;
  });
  GraphStore graph({GraphCheckpoint? checkpoint}) => GraphStore(
    root,
    GraphPolicy(
      {
        'worker': GraphRole(
          revision: '1',
          inputs: {},
          outputs: {
            'out': GraphPort('text', {'aggregate'}),
          },
          units: 1,
          effect: GraphEffectKind.unqueryable,
        ),
      },
      maxBudget: 3,
      maxParallel: 2,
    ),
    {
      'worker': (w) async {
        calls++;
        return {'out': w.task};
      },
    },
    effects: effects,
    checkpoint: checkpoint,
  );

  test('replacing admitted ID cannot hide a dispatched file worker', () async {
    await graph(
      checkpoint: (point, id) async {
        if (point == 'afterEffect') throw const GraphPause();
      },
    ).runPlan('run', {
      'version': 1,
      'budget': 3,
      'parallel': 2,
      'snapshot': <String, dynamic>{},
      'tasks': [
        {'id': 'a', 'role': 'worker', 'inputs': <String, dynamic>{}},
      ],
      'aggregate': ['a.out'],
    });
    expect(effects.calls, 1);
    final journal = File('${root.path}/run/events.jsonl');
    final rows = journal.readAsLinesSync().map(jsonDecode).toList();
    rows.last['worker'] = newId();
    journal.writeAsStringSync(
      '${rows.map(jsonEncode).join('\n')}\n',
      flush: true,
    );
    await expectLater(graph().status('run'), throwsFormatException);
    await expectLater(graph().resume('run'), throwsFormatException);
    expect(effects.calls, 1);
    expect(calls, 0);
  });

  // Exact file bytes produced by 86f1dce3, excluding ephemeral locks.
  // Each shorter prefix simulates a process exit at a durable boundary.
  for (final length in [0, 3, 4, 7, 8]) {
    test('stable graph with $length worker records', () async {
      final fixture =
          jsonDecode(
                File('test/fixtures/graph-86f1dce3.json').readAsStringSync(),
              )
              as Json;
      for (final entry in fixture.entries) {
        final file = File('${root.path}/completed/${entry.key}');
        String data = entry.value;
        if (length < 8) {
          if (entry.key.startsWith('blobs/')) continue;
          final worker = entry.key.startsWith('workers/');
          if (worker && length == 0) continue;
          data =
              '${LineSplitter.split(data).take(worker ? length : 2).join('\n')}\n';
        }
        file.parent.createSync(recursive: true);
        file.writeAsStringSync(data);
      }
      Directory(
        '${root.path}/completed/workers/.graph-unpublished',
      ).createSync(recursive: true);
      final result = await graph().resume('completed');
      expect(result['tasks']['a']['dispatches'], 1);
      expect(effects.calls, length == 0 ? 1 : 0);
      expect(calls, length == 0 || length == 4 ? 1 : 0);
      if (length == 3) {
        expect(result['tasks']['a']['status'], 'effectUnresolved');
      } else {
        expect(result['state'], 'completed');
        expect(result['budget']['charged'], 1);
        expect(
          result['digest'],
          'ae51dad660cef1113352a64291ef493865cc44e5878cf5df6d681058eaa55707',
        );
      }
    });
  }
}
