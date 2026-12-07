import 'dart:convert';

import 'package:flutter_agent_harness/http_transport.dart';
import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:test/test.dart';

const imageFixturePng =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Wl6lNAAAAAASUVORK5CYII=';

const Transport unusedImageTransport = _unexpectedTransport;

Stream<Json> _unexpectedTransport(_, _, _, _, _) =>
    throw StateError('Request serialization must not invoke the transport');

void testImageWire(
  String provider,
  WireClient client,
  List<dynamic> Function(Json) blocks, {
  required Json textPart,
  required Json imagePart,
}) {
  test(
    '$provider encodes ordered text and images, plus image-only messages',
    () {
      final block = ImageContent(
        'image/png',
        base64Decode(imageFixturePng),
      ).toJson();
      final history = {
        'role': 'user',
        'text': 'Describe this',
        'images': [block, block],
      };
      expect(blocks(client.request([history], {})), [
        textPart,
        imagePart,
        imagePart,
      ]);
      expect(
        blocks(
          client.request([
            {...history, 'text': ''},
          ], {}),
        ),
        [imagePart, imagePart],
      );
    },
  );
}
