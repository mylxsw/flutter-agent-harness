import 'package:flutter_agent_harness/runtime.dart';
import 'package:test/test.dart';

void main() {
  test(
    'model receives only schemas and denied effects never execute',
    () async {
      var writes = 0;
      final log = MemoryLog();
      final run = Run(
        log: log,
        tools: {
          'edit': Tool(
            (_) {
              writes++;
              return {};
            },
            schema: {'type': 'object'},
            diff: (_) => 'change',
          ),
        },
        approve: (_) async => false,
        model: (history, schemas) async {
          expect(schemas['edit'], {'type': 'object'});
          if (history.length == 1) return Reply.call('edit', {});
          expect(history.last['result']['status'], 'denied');
          return Reply.answer('Denied');
        },
      );
      expect(
        await run.execute('Edit'),
        'completed',
        reason: log.events.toString(),
      );
      expect(writes, 0);
    },
  );
  for (final cap in [null, 5]) {
    test('progressing tool loop with cap $cap', () async {
      final log = MemoryLog();
      final tools = {
        'advance': Tool((args) => {'step': args['step'] + 1}),
      };
      Future<Reply> model(List<Json> history, Map<String, Json> _) async {
        final step = history.length == 1
            ? 0
            : history.last['result']['step'] as int;
        return step == 30
            ? Reply.answer('Finished 30 steps')
            : Reply.call('advance', {'step': step});
      }

      final run = cap == null
          ? Run(model: model, tools: tools, log: log)
          : Run(model: model, tools: tools, log: log, maxTurns: cap);
      expect(
        await run.execute('Advance'),
        cap == null ? 'completed' : 'incomplete',
      );
      expect(
        log.events.where((e) => e['type'] == 'modelRequested').length,
        cap ?? 31,
      );
      expect(
        log.events.last['answer'],
        cap == null ? 'Finished 30 steps' : isNull,
      );
    });
  }
  test('turn cap must be positive', () {
    for (final cap in [0, -1]) {
      expect(
        () => Run(
          log: MemoryLog(),
          model: (_, _) async => Reply.answer('Done'),
          maxTurns: cap,
        ),
        throwsArgumentError,
      );
    }
  });
  test(
    'a completed tool result reaches the model before its final answer',
    () async {
      final log = MemoryLog();
      final run = Run(
        log: log,
        tools: {
          'read_file': Tool((_) => {'text': 'hello'}),
        },
        model: (history, tools) async {
          if (history.length == 1) return Reply.call('read_file', {});
          expect(history.last['result'], {'text': 'hello'});
          return Reply.answer('Received hello');
        },
      );
      expect(await run.execute('Read it'), 'completed');
      expect(log.events.last['answer'], 'Received hello');
      expect(
        log.events.map((e) => e['sequence']),
        orderedEquals(List.generate(log.events.length, (i) => i + 1)),
      );
    },
  );
  test('an incomplete model turn cannot publish an answer', () async {
    final log = MemoryLog();
    expect(
      await Run(
        log: log,
        model: (_, _) async => Reply.incomplete('truncated'),
      ).execute('Ask'),
      'incomplete',
    );
    expect(log.events.last.containsKey('answer'), isFalse);
  });
}
