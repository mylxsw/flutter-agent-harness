import 'dart:convert';
import 'package:flutter_agent_harness/runtime.dart';
import 'support/wire_parity.dart';

void main() {
  runReadEditParity('openai', 'OPENAI', '/chat/completions', (
    text,
    name,
    args,
    step,
  ) {
    Json chunk(Json delta, [String? stop]) => {
      'choices': [
        {'index': 0, 'delta': delta, 'finish_reason': stop},
      ],
    };
    final raw = jsonEncode(args);
    return [
      if (text.isNotEmpty) chunk({'content': text}),
      if (name != null) ...[
        chunk({
          'tool_calls': [
            {
              'index': 0,
              'id': 'call$step',
              'type': 'function',
              'function': {'name': name, 'arguments': raw.substring(0, 1)},
            },
          ],
        }),
        chunk({
          'tool_calls': [
            {
              'index': 0,
              'function': {'arguments': raw.substring(1)},
            },
          ],
        }),
      ],
      chunk({}, name == null ? 'stop' : 'tool_calls'),
      {
        'choices': [],
        'usage': {'prompt_tokens': 1000 + 100 * step, 'completion_tokens': 50},
      },
    ];
  });
}
