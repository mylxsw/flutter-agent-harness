import 'package:flutter_agent_harness/providers/gemini.dart';

import 'support/image_wire.dart';

void main() {
  testImageWire(
    'Gemini',
    GeminiClient('test', '', unusedImageTransport, false, null),
    (request) => request['contents'].single['parts'],
    textPart: {'text': 'Describe this'},
    imagePart: {
      'inlineData': {'mimeType': 'image/png', 'data': imageFixturePng},
    },
  );
}
