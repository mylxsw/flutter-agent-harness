import 'package:flutter_agent_harness/providers/openai_chat.dart';
import 'package:flutter_agent_harness/providers/openai_responses.dart';

import 'support/image_wire.dart';

void main() {
  const url = 'data:image/png;base64,$imageFixturePng';
  testImageWire(
    'OpenAI Chat',
    OpenAiChatClient('test', '', unusedImageTransport, false, null),
    (request) => request['messages'].single['content'],
    textPart: {'type': 'text', 'text': 'Describe this'},
    imagePart: {
      'type': 'image_url',
      'image_url': {'url': url},
    },
  );
  testImageWire(
    'OpenAI Responses',
    OpenAiResponsesClient('test', '', unusedImageTransport, false, null),
    (request) => request['input'].single['content'],
    textPart: {'type': 'input_text', 'text': 'Describe this'},
    imagePart: {'type': 'input_image', 'image_url': url},
  );
}
