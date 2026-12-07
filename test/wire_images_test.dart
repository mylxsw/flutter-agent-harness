import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/durable.dart';
import 'package:flutter_agent_harness/http_transport.dart';
import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/providers/anthropic.dart';
import 'package:flutter_agent_harness/providers/gemini.dart';
import 'package:flutter_agent_harness/providers/openai_chat.dart';
import 'package:flutter_agent_harness/providers/openai_responses.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

const png =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Wl6lNAAAAAASUVORK5CYII=';

void main() {
  Stream<Json> transport(_, _, _, _, _) => const Stream.empty();
  final clients = <String, (WireClient, List Function(Json), Json, Json)>{
    'OpenAI Chat': (
      OpenAiChatClient('test', '', transport, false, null),
      (request) => request['messages'].single['content'],
      {'type': 'text', 'text': 'Describe this'},
      {
        'type': 'image_url',
        'image_url': {'url': 'data:image/png;base64,$png'},
      },
    ),
    'OpenAI Responses': (
      OpenAiResponsesClient('test', '', transport, false, null),
      (request) => request['input'].single['content'],
      {'type': 'input_text', 'text': 'Describe this'},
      {'type': 'input_image', 'image_url': 'data:image/png;base64,$png'},
    ),
    'Anthropic': (
      AnthropicClient('test', '', transport, false, null),
      (request) => request['messages'].single['content'],
      {'type': 'text', 'text': 'Describe this'},
      {
        'type': 'image',
        'source': {'type': 'base64', 'media_type': 'image/png', 'data': png},
      },
    ),
    'Gemini': (
      GeminiClient('test', '', transport, false, null),
      (request) => request['contents'].single['parts'],
      {'text': 'Describe this'},
      {
        'inlineData': {'mimeType': 'image/png', 'data': png},
      },
    ),
  };
  for (final MapEntry(key: provider, value: (client, blocks, text, image))
      in clients.entries) {
    test(
      '$provider encodes ordered text and images, plus image-only messages',
      () {
        final block = ImageContent('image/png', base64Decode(png)).toJson();
        final history = {
          'role': 'user',
          'text': 'Describe this',
          'images': [block, block],
        };
        expect(blocks(client.request([history], {})), [text, image, image]);
        expect(
          blocks(
            client.request([
              {...history, 'text': ''},
            ], {}),
          ),
          [image, image],
        );
      },
    );
  }

  test(
    'local images survive restart and participate in request identity',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final workspace = Directory(p.join(root.path, 'work'))..createSync();
      final stored = SessionStore(
        Directory(p.join(root.path, 'store')),
      ).create(workspace);
      final screenshot = File(p.join(workspace.path, 'screenshot.png'))
        ..writeAsBytesSync(base64Decode(png));
      final image = await ImageContent.fromFile(screenshot);
      expect(image.toJson(), {
        'type': 'image',
        'mimeType': 'image/png',
        'data': png,
      });
      Future<Reply> model(List<Json> history, Map<String, Json> _) async {
        final first = history.firstWhere((m) => m['text'] == 'Describe this');
        expect(imageBlocks(first), [image.toJson()]);
        return Reply.answer('A pixel');
      }

      final first = await DurableSession(stored).submit(
        'first',
        'Describe this',
        model,
        (_) async => false,
        images: [image],
      );
      expect(first.code, 0);
      await screenshot.delete();
      final reopened = DurableSession(stored);
      final duplicate = await reopened.submit(
        'first',
        'Describe this',
        model,
        (_) async => false,
        images: [image],
      );
      expect(duplicate.duplicate, true);
      await expectLater(
        reopened.submit('first', 'Describe this', model, (_) async => false),
        throwsFormatException,
      );
      final followup = await reopened.submit(
        'second',
        'Describe it again',
        model,
        (_) async => false,
      );
      expect(followup.answer, 'A pixel');
    },
  );

  test('image loading rejects unsupported formats and missing files', () async {
    final root = Directory.systemTemp.createTempSync();
    addTearDown(() => root.deleteSync(recursive: true));
    final file = File(p.join(root.path, 'image.png'));
    await expectLater(ImageContent.fromFile(file), throwsFormatException);
    file.writeAsStringSync('not a PNG');
    await expectLater(ImageContent.fromFile(file), throwsFormatException);
    expect(() => ImageContent('image/png', []), throwsFormatException);
  });
}
