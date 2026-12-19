import 'package:flutter_agent_harness/harness.dart';
import 'package:flutter_agent_harness/providers/gemini.dart';
import 'package:test/test.dart';

import 'support/host_wire.dart';

void main() {
  test('Gemini request options and empty tools', () {
    GeminiClient gemini(String model, {int? budget}) => GeminiClient(
      model,
      '',
      noWire,
      true,
      null,
      thinkingLevel: ThinkingLevel.medium,
      thinkingBudget: budget,
    );
    Json? config(GeminiClient client) =>
        client.request([], {})['generationConfig']['thinkingConfig'];
    expectHostToolOptions(gemini('gemini-3.1-pro-preview'));
    expect(config(gemini('gemini-3.1-pro-preview')), {
      'includeThoughts': true,
      'thinkingLevel': 'MEDIUM',
    });
    expect(config(gemini('gemini-3-pro-preview'))?['thinkingLevel'], 'HIGH');
    expect(
      config(gemini('gemini-2.5-flash', budget: 512))?['thinkingBudget'],
      512,
    );
    for (final model in [
      'gemini-2.0-flash',
      'gemini-2.5-flash-image',
      'gemini-3-pro-image-preview',
    ]) {
      expect(config(gemini(model)), isNull);
    }
    expect(
      config(GeminiClient('gemini-3.1-pro-preview', '', noWire, true, null)),
      isNull,
    );
  });

  test('Gemini separates visible thoughts from opaque continuation', () async {
    for (final stream in [false, true]) {
      final gemini = GeminiClient(
        'gemini-3.1-pro-preview',
        '',
        noWire,
        stream,
        null,
      );
      expect(
        await thoughts(gemini, [
          {
            'candidates': [
              {
                'finishReason': 'STOP',
                'content': {
                  'parts': [
                    {
                      'thought': true,
                      'text': 'gemini thought',
                      'thoughtSignature': 'opaque-gemini',
                    },
                    {'text': 'answer'},
                  ],
                },
              },
            ],
          },
        ]),
        'gemini thought',
      );
    }
  });
}
