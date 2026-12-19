import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/harness.dart';
import 'package:flutter_agent_harness/http_io.dart';
import 'package:flutter_agent_harness/providers/anthropic.dart';
import 'package:test/test.dart';

import 'support/host_wire.dart';

void main() {
  test('Anthropic request options and empty tools', () {
    final anthropic = AnthropicClient(
      'claude-sonnet',
      '',
      noWire,
      true,
      1500,
      thinkingLevel: ThinkingLevel.high,
      thinkingBudget: 2000,
    );
    expectHostToolOptions(anthropic);
    expect(anthropic.request([], {})['thinking']['budget_tokens'], 1499);
    anthropic.thinkingBudget = 1200;
    expect(anthropic.request([], {})['thinking']['budget_tokens'], 1200);
    expect(
      anthropic.request([
        {
          'role': 'assistant',
          'calls': [
            {
              'toolCallId': 'call',
              'name': 'lookup',
              'arguments': <String, dynamic>{},
            },
          ],
        },
      ], {}),
      isNot(contains('thinking')),
    );
  });

  test(
    'Anthropic separates visible thoughts from opaque continuation',
    () async {
      final anthropic = AnthropicClient('claude', '', noWire, true, null);
      final frames = <Json>[
        {
          'type': 'content_block_start',
          'index': 0,
          'content_block': {'type': 'thinking', 'thinking': ''},
        },
        {
          'type': 'content_block_delta',
          'index': 0,
          'delta': {'type': 'thinking_delta', 'thinking': 'claude thought'},
        },
        {
          'type': 'content_block_delta',
          'index': 0,
          'delta': {'type': 'signature_delta', 'signature': 'opaque-claude'},
        },
        {'type': 'content_block_stop', 'index': 0},
        {
          'type': 'content_block_start',
          'index': 1,
          'content_block': {
            'type': 'redacted_thinking',
            'data': 'opaque-block',
          },
        },
        {
          'type': 'message_delta',
          'delta': {'stop_reason': 'end_turn'},
        },
        {'type': 'message_stop'},
      ];
      final decoded = await anthropic
          .decode(Stream.fromIterable(frames))
          .toList();
      expect(decoded.whereType<ThinkingDelta>().single.text, 'claude thought');
      expect(
        jsonEncode(decoded.whereType<AttemptCompleted>().single.continuation),
        contains('opaque-claude'),
      );
      expect(
        await thoughts(AnthropicClient('claude', '', noWire, false, null), [
          {
            'type': 'message',
            'stop_reason': 'end_turn',
            'content': [
              {
                'type': 'thinking',
                'thinking': 'plain thought',
                'signature': 'opaque',
              },
            ],
          },
        ]),
        'plain thought',
      );
    },
  );

  test(
    'custom authentication reaches the standard count endpoint and errors stay typed',
    () async {
      const secret = 'synthetic-count-auth';
      final paths = <String>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        paths.add(request.uri.path);
        expect(request.headers.value('authorization'), 'Bearer $secret');
        expect(request.headers.value('anthropic-version'), '2023-06-01');
        await request.drain<void>();
        if (request.uri.path.endsWith('count_tokens')) {
          request.response.write(jsonEncode({'input_tokens': 42}));
        } else {
          request.response.statusCode = 401;
          request.response.write(
            jsonEncode({
              'error': {'type': 'authentication_error', 'message': secret},
            }),
          );
        }
        await request.response.close();
      });
      final client = AnthropicClient(
        'fixture',
        '',
        ioTransport('http://127.0.0.1:${server.port}/base'),
        false,
        null,
        endpointPath: '/custom/anthropic',
        extraHeaders: {
          'Authorization': 'Bearer $secret',
          'Anthropic-Version': 'ignored',
        },
      )..providerCounting = true;
      expect(await client.countInput([], {}, Cancellation()), 42);
      await expectLater(
        client.stream([], {}, Cancellation()).drain<void>(),
        throwsA(
          isA<ModelError>().having((e) => e.toJson(), 'error', {
            'kind': 'authentication',
            'httpStatus': 401,
          }),
        ),
      );
      expect(paths, ['/base/v1/messages/count_tokens', '/custom/anthropic']);
    },
  );
}
