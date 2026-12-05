import 'dart:convert';
import 'support/wire_parity.dart';

void main() => runReadEditParity(
  'openai',
  'OPENAI',
  '/chat/completions',
  (text, name, args, step) => [
    {
      'choices': [
        {
          'index': 0,
          'message': {
            'role': 'assistant',
            'content': text,
            if (name != null)
              'tool_calls': [
                {
                  'type': 'function',
                  'id': 'call$step',
                  'function': {'name': name, 'arguments': jsonEncode(args)},
                },
              ],
          },
          'finish_reason': name == null ? 'stop' : 'tool_calls',
        },
      ],
      'usage': {'prompt_tokens': 1100, 'completion_tokens': 50},
    },
  ],
  streaming: false,
);
