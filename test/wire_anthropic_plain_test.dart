import 'support/wire_parity.dart';

void main() => runReadEditParity(
  'anthropic',
  'ANTHROPIC',
  '/messages',
  (text, name, args, step) => [
    {
      'type': 'message',
      'content': [
        if (text.isNotEmpty) {'type': 'text', 'text': text},
        if (name != null)
          {'type': 'tool_use', 'name': name, 'id': 'call$step', 'input': args},
      ],
      'stop_reason': name == null ? 'end_turn' : 'tool_use',
      'usage': {'input_tokens': 1100, 'output_tokens': 50},
    },
  ],
  streaming: false,
);
