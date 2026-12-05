import 'package:flutter_agent_harness/runtime.dart';
import 'package:test/test.dart';

void main() {
  test(
    'an approval received after the deadline pauses before applying the write',
    () async {
      final log = MemoryLog();
      var now = DateTime.utc(2030), writes = 0;
      final run = Run(
        log: log,
        clock: () => now,
        deadline: now.add(const Duration(seconds: 10)),
        model: (history, tools) async => history.last['role'] == 'tool'
            ? Reply.answer('done')
            : Reply.call('edit', {}),
        tools: {
          'edit': Tool((_) {
            writes++;
            return {'status': 'ok'};
          }, diff: (_) => '+new'),
        },
        approve: (_) async {
          now = now.add(const Duration(seconds: 20));
          return true;
        },
      );
      expect(await run.execute('edit'), 'paused');
      expect(writes, 0);
      expect(log.events.where((e) => e['type'] == 'toolStarted'), isEmpty);
      expect(log.events.last['checkpoint']['next']['kind'], 'toolCalls');
    },
  );
}
