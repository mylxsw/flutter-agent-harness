import 'dart:convert';
import 'support/wire_parity.dart';

void main() => runReadEditParity(
  'openai-responses',
  'OPENAI',
  '/responses',
  (text, name, args, step) => [
    {
      'status': 'completed',
      'output': [
        if (text.isNotEmpty)
          {
            'type': 'message',
            'content': [
              {'type': 'output_text', 'text': text},
            ],
          },
        if (name != null)
          {
            'type': 'function_call',
            'call_id': 'call$step',
            'name': name,
            'arguments': jsonEncode(args),
          },
      ],
      'usage': {'input_tokens': 1100, 'output_tokens': 50},
    },
  ],
  streaming: false,
);
