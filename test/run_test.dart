import 'package:flutter_agent_harness/runtime.dart';
import 'package:test/test.dart';

void main() {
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
