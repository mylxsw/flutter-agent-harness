import 'dart:convert';
import 'support/wire_parity.dart';

void main() => runReadEditParity(
  'openai-responses',
  'OPENAI',
  '/responses',
  (text, name, args, step) => [
    if (text.isNotEmpty) {'type': 'response.output_text.delta', 'delta': text},
    if (name != null) ...[
      {
        'type': 'response.output_item.added',
        'output_index': 1,
        'item': {'type': 'function_call', 'call_id': 'call$step', 'name': name},
      },
      {
        'type': 'response.function_call_arguments.delta',
        'output_index': 1,
        'delta': jsonEncode(args),
      },
      {
        'type': 'response.function_call_arguments.done',
        'output_index': 1,
        'arguments': jsonEncode(args),
      },
    ],
    {
      'type': 'response.completed',
      'response': {
        'usage': {'input_tokens': 1000 + 100 * step, 'output_tokens': 50},
      },
    },
  ],
);
