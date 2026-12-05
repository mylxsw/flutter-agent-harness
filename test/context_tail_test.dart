import 'package:flutter_agent_harness/context.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:test/test.dart';

void main() {
  test(
    'the protected tail keeps the newest complete exchange even when it exceeds its token share',
    () async {
      final events = <Json>[
        {
          'type': 'runStarted',
          'sequence': 1,
          'message': 'Keep the instruction',
        },
      ];
      final history = <Json>[
        {'role': 'user', 'text': 'Keep the instruction'},
      ];
      for (var i = 0; i < 8; i++) {
        final call = {
          'toolCallId': 'id$i',
          'name': 'read_file',
          'arguments': {'path': 'file$i'},
        };
        final result = {'status': 'ok', 'text': 'a' * (i == 7 ? 4500 : 300)};
        events.add({
          'type': 'toolFinished',
          'sequence': i + 2,
          ...call,
          'result': result,
        });
        history.addAll([
          {
            'role': 'assistant',
            'calls': [call],
          },
          {'role': 'tool', ...call, 'result': result},
        ]);
      }
      final planner = ContextPlanner(
        4500,
        512,
        () => events,
        (type, data) => events.add({'type': type, ...data}),
        null,
      );
      final view = await planner.prepare(
        history,
        {},
        Cancellation(),
        force: true,
      );
      final commit = events.singleWhere(
        (e) => e['type'] == 'compactionCommitted',
      );
      expect(commit['toSequence'], 8);
      expect(
        view.where((m) => m['role'] == 'tool').map((m) => m['toolCallId']),
        ['id7'],
      );
      expect(
        view
            .where((m) => m['role'] == 'assistant')
            .single['calls'][0]['toolCallId'],
        'id7',
      );
      expect(view.any((m) => m['text'] == 'Keep the instruction'), true);
    },
  );
}
