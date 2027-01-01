import 'package:test/test.dart';
import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/providers/anthropic.dart';
import 'package:flutter_agent_harness/providers/gemini.dart';
import 'package:flutter_agent_harness/providers/openai_chat.dart';
import 'package:flutter_agent_harness/providers/openai_responses.dart';

Stream<Json> unused(
  String p,
  Map<String, String> h,
  Json b,
  bool s,
  Cancellation c,
) => const Stream.empty();

void main() {
  test('output limits and explicit DeepSeek thinking controls', () {
    expect(
      OpenAiResponsesClient('m', '', unused, true, null).request([], {}),
      isNot(contains('max_output_tokens')),
    );
    expect(
      OpenAiResponsesClient(
        'm',
        '',
        unused,
        true,
        20,
      ).request([], {})['max_output_tokens'],
      20,
    );
    expect(
      GeminiClient(
        'm',
        '',
        unused,
        true,
        null,
      ).request([], {})['generationConfig'],
      isNot(contains('maxOutputTokens')),
    );
    expect(
      GeminiClient(
        'm',
        '',
        unused,
        true,
        20,
      ).request([], {})['generationConfig']['maxOutputTokens'],
      20,
    );
    expect(
      AnthropicClient(
        'm',
        '',
        unused,
        true,
        null,
      ).request([], {})['max_tokens'],
      8192,
    );
    final a = AnthropicClient(
      'm',
      '',
      unused,
      true,
      null,
      omitMaxOutputTokens: true,
      disableThinking: true,
    ).request([], {});
    expect(a, isNot(contains('max_tokens')));
    expect(a['thinking'], {'type': 'disabled'});
    final chat = OpenAiChatClient(
      'm',
      '',
      unused,
      true,
      null,
      disableThinking: true,
      thinkingLevel: ThinkingLevel.high,
    ).request([], {});
    expect(chat['thinking'], {'type': 'disabled'});
    expect(chat, isNot(contains('reasoning_effort')));
  });
  test('native search can coexist with function tools', () {
    final tools = <String, Json>{
      'f': {'type': 'object'},
    };
    expect(
      AnthropicClient(
        'm',
        '',
        unused,
        true,
        null,
        webSearch: true,
      ).request([], tools)['tools'],
      hasLength(2),
    );
    expect(
      OpenAiResponsesClient(
        'm',
        '',
        unused,
        true,
        null,
        webSearch: true,
      ).request([], tools)['tools'],
      hasLength(2),
    );
    expect(
      GeminiClient(
        'm',
        '',
        unused,
        true,
        null,
        webSearch: true,
      ).request([], tools)['tools'],
      hasLength(2),
    );
  });
  test('citation metadata survives plain and stream decoding', () async {
    final a = AnthropicClient('m', '', unused, false, null);
    final ad = await a
        .decode(
          Stream.value({
            'type': 'message',
            'content': [
              {
                'type': 'text',
                'text': 'x',
                'citations': [
                  {'url': 'https://example.com'},
                ],
              },
            ],
            'stop_reason': 'end_turn',
          }),
        )
        .toList();
    expect(
      ad.whereType<CitationReported>().single.data['url'],
      'https://example.com',
    );
    final r = OpenAiResponsesClient('m', '', unused, true, null);
    final rd = await r
        .decode(
          Stream.fromIterable([
            {
              'type': 'response.output_text.annotation.added',
              'annotation': {'url': 'https://example.com'},
            },
            {'type': 'response.completed', 'response': {}},
          ]),
        )
        .toList();
    expect(
      rd.whereType<CitationReported>().single.data['url'],
      'https://example.com',
    );
    final plain = OpenAiResponsesClient('m', '', unused, false, null);
    final response = await plain
        .decode(
          Stream.value({
            'status': 'completed',
            'output': [
              {
                'type': 'message',
                'content': [
                  {
                    'type': 'output_text',
                    'text': 'answer',
                    'annotations': [
                      {'url': 'https://example.com'},
                    ],
                  },
                ],
              },
            ],
          }),
        )
        .toList();
    expect(response.whereType<CitationReported>().single.data, {
      'url': 'https://example.com',
    });
    expect(response.whereType<TextDelta>().single.text, 'answer');
    final g = GeminiClient('m', '', unused, false, null);
    final gd = await g
        .decode(
          Stream.value({
            'candidates': [
              {
                'content': {
                  'parts': [
                    {'text': 'x'},
                  ],
                },
                'groundingMetadata': {
                  'groundingChunks': [
                    {
                      'web': {'uri': 'https://example.com'},
                    },
                  ],
                },
                'finishReason': 'STOP',
              },
            ],
          }),
        )
        .toList();
    expect(
      gd.whereType<CitationReported>().single.data,
      contains('groundingChunks'),
    );
  });
  test('Anthropic search results expose only URL and title', () async {
    final client = AnthropicClient(
      'm',
      '',
      unused,
      false,
      null,
      webSearch: true,
    );
    final events = await client
        .decode(
          Stream.value({
            'type': 'message',
            'stop_reason': 'end_turn',
            'content': [
              {
                'type': 'web_search_tool_result',
                'content': [
                  {
                    'type': 'web_search_result',
                    'url': 'https://example.com',
                    'title': 'ok',
                    'encrypted_content': 'private',
                  },
                ],
              },
            ],
          }),
        )
        .toList();
    expect(events.whereType<CitationReported>().single.data, {
      'url': 'https://example.com',
      'title': 'ok',
    });
  });
  test(
    'Responses fills missing citations from the snapshot only once',
    () async {
      final client = OpenAiResponsesClient('m', '', unused, true, null);
      final events = await client
          .decode(
            Stream.fromIterable([
              {
                'type': 'response.output_text.annotation.added',
                'annotation': {'url': 'one', 'title': 'first'},
              },
              {'type': 'response.output_text.delta', 'delta': 'answer'},
              {
                'type': 'response.completed',
                'response': {
                  'status': 'completed',
                  'output': [
                    {
                      'type': 'message',
                      'content': [
                        {
                          'type': 'output_text',
                          'text': 'answer',
                          'annotations': [
                            {'title': 'first', 'url': 'one'},
                            {'url': 'two'},
                          ],
                        },
                      ],
                    },
                  ],
                },
              },
            ]),
          )
          .toList();
      expect(events.whereType<CitationReported>().map((e) => e.data['url']), [
        'one',
        'two',
      ]);
    },
  );

  test('duplicate tool names are accepted only when consistent', () async {
    final c = OpenAiChatClient('m', '', unused, true, null);
    Json frame(String name, String args, String? reason, [String id = 'id']) =>
        {
          'choices': [
            {
              'index': 0,
              'delta': {
                'tool_calls': [
                  {
                    'index': 0,
                    'id': id,
                    'function': {'name': name, 'arguments': args},
                  },
                ],
              },
              'finish_reason': reason,
            },
          ],
        };
    Stream<ModelDelta> proxy(List<Json> frames) => OpenAiChatClient(
      'm',
      '',
      (_, _, _, _, _) => Stream.fromIterable(frames),
      true,
      null,
    ).stream([], {'read': {}, 'read_page': {}}, Cancellation());
    for (final frames in [
      for (final names in [
        ['read', '_page'],
        ['read', 'read_page'],
        ['read_', 'page'],
        ['read_', 'read_page'],
        ['read_page', ''],
        ['', 'read_page'],
      ])
        [
          frame(names.first, '{"x":', null),
          frame(names.last, '1}', 'tool_calls'),
        ],
      [
        frame('read_', '{}', null),
        frame('read_', '', null),
        frame('page', '{"x":1}', 'tool_calls'),
      ],
    ]) {
      final assembled = ResponseAssembler();
      await proxy(frames).forEach(assembled.add);
      final call = assembled.finish().calls.single;
      expect(call.name, 'read_page');
      expect(call.providerId, 'id');
      expect(call.arguments, {'x': 1});
    }
    final short = ResponseAssembler();
    await proxy([
      frame('read', '{}', null),
      frame('', '{"x":2}', 'tool_calls'),
    ]).forEach(short.add);
    final shortCall = short.finish().calls.single;
    expect(shortCall.name, 'read');
    expect(shortCall.arguments, {'x': 2});
    for (final frames in [
      [frame('read_', '{}', 'tool_calls')],
      [frame('read', '', null), frame('_page', '{}', 'tool_calls', 'changed')],
      [frame('read_', '', null), frame('page', '{}', 'tool_calls', 'changed')],
      [frame('read_', '', null), frame('other', '{}', 'tool_calls')],
    ]) {
      await expectLater(proxy(frames).toList(), throwsA(isA<ModelError>()));
    }
    final events = await c
        .decode(
          Stream.fromIterable([
            frame('f', '{"x":', null),
            frame('f', '1}', 'tool_calls'),
          ]),
        )
        .toList();
    final assembler = ResponseAssembler();
    for (final event in events) {
      assembler.add(event);
    }
    expect(assembler.finish().calls.single.arguments, {'x': 1});
    expect(
      c
          .decode(
            Stream.fromIterable([
              frame('f', '', null),
              frame('g', '', 'tool_calls'),
            ]),
          )
          .toList(),
      throwsA(isA<ModelError>()),
    );
  });
  test('a Gemini thought signature remains available for replay', () async {
    final client = GeminiClient(
      'm',
      '',
      (_, _, _, _, _) => Stream.value({
        'candidates': [
          {
            'content': {
              'parts': [
                {'text': 'answer', 'thoughtSignature': 'opaque'},
              ],
            },
            'groundingMetadata': {'groundingChunks': []},
            'finishReason': 'STOP',
          },
        ],
      }),
      false,
      null,
      webSearch: true,
    );
    Object? saved;
    final result = await Run(
      log: MemoryLog(),
      client: client,
      saveContinuation: (_, _, data) {
        saved = data;
        return {};
      },
    ).execute('news');
    expect(result, 'completed');
    expect((saved as List).single['thoughtSignature'], 'opaque');
  });

  test('runtime publishes citations with credential redaction', () async {
    final client = OpenAiResponsesClient(
      'm',
      'fixture-api-key',
      (p, h, b, s, c) => Stream.fromIterable([
        {'type': 'response.output_text.delta', 'delta': 'answer'},
        {
          'type': 'response.output_text.annotation.added',
          'annotation': {
            'url': 'https://example.com',
            'title': 'private-secret',
            'custom': {'start_index': 72941, 'password': 'sensitive-field'},
            'source': 'demo-value',
            'providerEcho': 'fixture-api-key',
          },
        },
        {
          'type': 'response.output_text.annotation.added',
          'annotation': {'url': 'https://example.com/?api_key=demo-value'},
        },
        {'type': 'response.completed', 'response': {}},
      ]),
      true,
      null,
    );
    final log = MemoryLog();
    final result = await Run(
      log: log,
      client: client,
      evidenceCredentials: {'private-secret', '72941'},
    ).execute('hello');
    expect(result, 'completed');
    final event = log.events.singleWhere((e) => e['type'] == 'modelResponded');
    expect(event['citations'].toString(), contains('https://example.com'));
    for (final marker in [
      'private-secret',
      'demo-value',
      '72941',
      'sensitive-field',
      'fixture-api-key',
    ]) {
      expect(event['citations'].toString(), isNot(contains(marker)));
    }
  });
  test(
    'Anthropic search blocks survive a streamed client-tool exchange',
    () async {
      final client = AnthropicClient(
        'm',
        '',
        unused,
        true,
        null,
        webSearch: true,
      );
      final frames = <Json>[
        {
          'type': 'content_block_start',
          'index': 0,
          'content_block': {
            'type': 'server_tool_use',
            'id': 'srv',
            'name': 'web_search',
            'input': {},
          },
        },
        {
          'type': 'content_block_delta',
          'index': 0,
          'delta': {
            'type': 'input_json_delta',
            'partial_json': '{"query":"test"}',
          },
        },
        {'type': 'content_block_stop', 'index': 0},
        {
          'type': 'content_block_start',
          'index': 1,
          'content_block': {
            'type': 'web_search_tool_result',
            'tool_use_id': 'srv',
            'content': [
              {
                'type': 'web_search_result',
                'url': 'https://example.org',
                'encrypted_content': 'opaque',
              },
            ],
          },
        },
        {'type': 'content_block_stop', 'index': 1},
        {
          'type': 'content_block_start',
          'index': 2,
          'content_block': {
            'type': 'tool_use',
            'id': 'client',
            'name': 'f',
            'input': {},
          },
        },
        {
          'type': 'content_block_delta',
          'index': 2,
          'delta': {'type': 'input_json_delta', 'partial_json': '{}'},
        },
        {'type': 'content_block_stop', 'index': 2},
        {
          'type': 'message_delta',
          'delta': {'stop_reason': 'tool_use'},
        },
        {'type': 'message_stop'},
      ];
      final events = await client.decode(Stream.fromIterable(frames)).toList();
      final assembler = ResponseAssembler();
      for (final e in events) {
        assembler.add(e);
      }
      expect(assembler.citations.single['data'], {
        'url': 'https://example.org',
      });
      expect(assembler.finish().calls.single.name, 'f');
      final continuation = assembler.terminal!.continuation as List;
      expect(continuation[0]['input'], {'query': 'test'});
      expect(continuation[1]['type'], 'web_search_tool_result');
    },
  );
}
