import 'dart:convert';
import 'support/wire_parity.dart';

void main() => runReadEditParity(
  'anthropic',
  'ANTHROPIC',
  '/messages',
  (text, name, args, step) => [
    {
      'type': 'message_start',
      'message': {
        'id': 'message$step',
        'usage': {'input_tokens': 1000 + 100 * step},
      },
    },
    if (text.isNotEmpty) ...[
      {
        'type': 'content_block_start',
        'index': 0,
        'content_block': {'type': 'text', 'text': ''},
      },
      {
        'type': 'content_block_delta',
        'index': 0,
        'delta': {'type': 'text_delta', 'text': text},
      },
      {'type': 'content_block_stop', 'index': 0},
    ],
    if (name != null) ...[
      {
        'type': 'content_block_start',
        'index': 1,
        'content_block': {
          'type': 'tool_use',
          'id': 'call$step',
          'name': name,
          'input': {},
        },
      },
      {
        'type': 'content_block_delta',
        'index': 1,
        'delta': {'type': 'input_json_delta', 'partial_json': jsonEncode(args)},
      },
      {'type': 'content_block_stop', 'index': 1},
    ],
    {
      'type': 'message_delta',
      'delta': {'stop_reason': name == null ? 'end_turn' : 'tool_use'},
      'usage': {'output_tokens': 50},
    },
    {'type': 'message_stop'},
  ],
);
