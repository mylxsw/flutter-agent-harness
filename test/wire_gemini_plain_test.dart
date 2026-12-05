import 'support/wire_parity.dart';

void main() => runReadEditParity(
  'gemini',
  'GEMINI',
  ':generateContent',
  (text, name, args, step) => [
    {
      'candidates': [
        {
          'content': {
            'parts': [
              if (text.isNotEmpty) {'text': text},
              if (name != null)
                {
                  'functionCall': {'name': name, 'args': args},
                },
            ],
          },
          'finishReason': 'STOP',
        },
      ],
      'usageMetadata': {'promptTokenCount': 1100, 'candidatesTokenCount': 50},
    },
  ],
  streaming: false,
);
