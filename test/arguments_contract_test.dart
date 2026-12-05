import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/model.dart';
import 'package:test/test.dart';

class BrokenArguments implements ModelClient {
  final String raw;
  BrokenArguments(this.raw);
  @override
  String get adapter => 'fixture';
  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> tools,
    Cancellation cancel,
  ) async* {
    if (history.last['role'] == 'tool') {
      yield TextDelta(history.last['result']['reason']);
      yield AttemptCompleted('endTurn', 'stop');
      return;
    }
    yield CallFragment(0, raw, name: 'effect', id: 'call1');
    yield AttemptCompleted('toolUse', 'tool_use');
  }
}

void main() {
  for (final raw in ['{"n":', '[]', '{"n":0}']) {
    test('invalid arguments $raw return evidence without dispatch', () async {
      final log = MemoryLog();
      final status = await Run(
        log: log,
        client: BrokenArguments(raw),
        tools: {
          'effect': Tool(
            (_) => throw StateError('Unexpected effect'),
            schema: {
              'type': 'object',
              'properties': {
                'n': {'type': 'integer', 'minimum': 1},
              },
              'required': ['n'],
            },
          ),
        },
      ).execute('edit');
      expect(status, 'completed');
      expect(log.events.last['answer'], 'invalidArguments');
      expect(log.events.where((r) => r['type'] == 'toolStarted'), isEmpty);
      expect(
        log.events.where((r) => r['type'] == 'toolProposed'),
        hasLength(1),
      );
    });
  }
}
