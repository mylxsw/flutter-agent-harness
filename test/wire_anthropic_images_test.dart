import 'package:flutter_agent_harness/providers/anthropic.dart';

import 'support/image_wire.dart';

void main() {
  testImageWire(
    'Anthropic',
    AnthropicClient('test', '', unusedImageTransport, false, null),
    (request) => request['messages'].single['content'],
    textPart: {'type': 'text', 'text': 'Describe this'},
    imagePart: {
      'type': 'image',
      'source': {
        'type': 'base64',
        'media_type': 'image/png',
        'data': imageFixturePng,
      },
    },
  );
}
