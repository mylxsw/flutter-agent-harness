import 'support/wire_parity.dart';

void main() => runReadEditParity(
  'gemini',
  'GEMINI',
  ':streamGenerateContent',
  (text, name, args, step) => [
    {
      'candidates': [
        {
          'index': 0,
          'content': {
            'role': 'model',
            'parts': [
              if (text.isNotEmpty) {'text': text},
              if (name != null)
                {
                  'functionCall': {
                    'name': name,
                    'args': args,
                    'id': 'call$step',
                  },
                },
            ],
          },
          'finishReason': 'STOP',
        },
      ],
      'usageMetadata': {
        'promptTokenCount': 1000 + 100 * step,
        'candidatesTokenCount': 50,
      },
    },
  ],
);
