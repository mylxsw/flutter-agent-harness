import 'dart:convert';

import 'package:flutter_agent_harness/engine.dart';

import 'rpc.dart';

(String, List<ImageContent>) decodePrompt(Object? prompt) {
  if (prompt is! List || prompt.isEmpty) {
    throw const RpcError(invalidParams, 'Expected a non-empty prompt list.');
  }
  final text = <String>[];
  final images = <ImageContent>[];
  var imageBytes = 0;

  void image(String mime, String data) {
    try {
      if (data.length > ((ImageContent.maxBytes + 2) ~/ 3) * 4) {
        throw const FormatException();
      }
      final bytes = base64Decode(data);
      imageBytes += bytes.length;
      if (imageBytes > 4 * ImageContent.maxBytes) {
        throw const FormatException();
      }
      images.add(ImageContent(mime, bytes));
    } on FormatException {
      throw const RpcError(
        invalidParams,
        'Use valid base64 PNG, JPEG, GIF or WebP data up to 5 MiB per image and 20 MiB per prompt.',
      );
    }
  }

  for (final block in prompt) {
    switch (block) {
      case {'type': 'text', 'text': final String value}:
        text.add(value);
      case {
        'type': 'image',
        'mimeType': final String mime,
        'data': final String data,
      }:
        image(mime, data);
      case {
        'type': 'resource_link',
        'name': final String name,
        'uri': final String uri,
      }:
        text.add('$name ($uri)');
      case {
        'type': 'resource',
        'resource': {'uri': final String uri, 'text': final String value},
      }:
        text.add('$uri\n$value');
      case {
        'type': 'resource',
        'resource': {'uri': final String uri, 'blob': final String data},
      }:
        final resource = (block as Json)['resource'] as Json;
        final mime = resource['mimeType'];
        if (mime is String && mime.startsWith('image/')) {
          image(mime, data);
          text.add(uri);
        } else {
          text.add('Binary resource: $uri');
        }
      default:
        throw const RpcError(
          invalidParams,
          'Unsupported or malformed prompt content.',
        );
    }
  }
  final message = text.join('\n\n');
  if (message.trim().isEmpty && images.isEmpty) {
    throw const RpcError(invalidParams, 'The prompt is empty.');
  }
  return (message, images);
}
