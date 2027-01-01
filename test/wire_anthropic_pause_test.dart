import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/providers/anthropic.dart'; // adapter:anthropic
import 'package:flutter_agent_harness/runtime.dart';
import 'package:test/test.dart';

const search = {
  'type': 'server_tool_use',
  'id': 'srv',
  'name': 'web_search',
  'input': {'query': 'news'},
};
const result = {
  'type': 'web_search_tool_result',
  'tool_use_id': 'srv',
  'content': [
    {'type': 'web_search_result', 'encrypted_content': 'opaque'},
  ],
};
const citation = {
  'type': 'web_search_result_location',
  'url': 'https://example.org',
};
const preface = {
  'type': 'text',
  'text': 'Found ',
  'citations': [citation],
};
const answer = {'type': 'text', 'text': 'it.'};
const call = {
  'type': 'tool_use',
  'id': 'c',
  'name': 'lookup',
  'input': <String, dynamic>{},
};

Json message(String reason, List<Json> content) => {
  'type': 'message',
  'usage': {'input_tokens': 10, 'output_tokens': 3},
  'content': content,
  'stop_reason': reason,
};

List<Json> block(int index, Json start, [List<Json> deltas = const []]) => [
  {'type': 'content_block_start', 'index': index, 'content_block': start},
  for (final delta in deltas)
    {'type': 'content_block_delta', 'index': index, 'delta': delta},
  {'type': 'content_block_stop', 'index': index},
];

List<Json> end(String reason) => [
  {
    'type': 'message_delta',
    'delta': {'stop_reason': reason},
    'usage': {'output_tokens': 3},
  },
  {'type': 'message_stop'},
];

void main() {
  test('resuming native requests retains their output format', () async {
    final requests = <Json>[];
    final client = AnthropicClient(
      'm',
      '',
      (_, _, body, _, _) {
        requests.add(body);
        return Stream.value(
          requests.length == 1
              ? message('pause_turn', [search])
              : message('end_turn', [
                  {'type': 'text', 'text': '{}'},
                ]),
        );
      },
      false,
      null,
      webSearch: true,
    );
    final body = client.request([], {})
      ..['output_config'] = {
        'format': {'type': 'json_schema'},
      };
    final assembled = ResponseAssembler();
    await client
        .decode(client.frames('v1/messages', body, false, Cancellation()))
        .forEach(assembled.add);
    expect(assembled.finish().text, '{}');
    expect(requests, hasLength(2));
    expect(requests.last['output_config'], body['output_config']);
  });

  for (final key in ['url', 'password', null]) {
    test(
      key == null
          ? 'safe search results remain available for replay'
          : 'sensitive search $key prevents continuation persistence',
      () async {
        final hit = {
          'type': 'web_search_result',
          'url': 'https://example.org',
          if (key != null)
            key: key == 'url'
                ? 'https://example.org/?api_key=demo-value'
                : 'hidden-value',
        };
        final client = AnthropicClient(
          'm',
          '',
          (_, _, _, _, _) => Stream.value(
            message('end_turn', [
              search,
              {
                ...result,
                'content': [hit],
              },
              answer,
            ]),
          ),
          false,
          null,
          webSearch: true,
        );
        Object? saved;
        final log = MemoryLog();
        expect(
          await Run(
            client: client,
            log: log,
            saveContinuation: (_, _, data) {
              saved = data;
              return {};
            },
          ).execute('news'),
          'completed',
        );
        expect(saved, key == null ? isNotNull : isNull);
        expect(log.events.toString(), isNot(contains('demo-value')));
      },
    );
  }

  test('multiple plain pauses complete within one runtime turn', () async {
    final bodies = <Json>[];
    final client = AnthropicClient(
      'm',
      '',
      (path, headers, body, stream, cancel) {
        bodies.add(body);
        return Stream.value(switch (bodies.length) {
          1 => {
            ...message('pause_turn', [search]),
            'container': {'id': 'box'},
          },
          2 => message('pause_turn', [result, preface]),
          _ => message('end_turn', [answer]),
        });
      },
      false,
      null,
      webSearch: true,
    );
    final log = MemoryLog();
    expect(
      await Run(client: client, log: log, maxTurns: 1).execute('news'),
      'completed',
    );
    expect(bodies, hasLength(3));
    expect(bodies.first['messages'], hasLength(1));
    expect(bodies.last, {
      ...bodies.first,
      'container': 'box',
      'messages': [
        ...bodies.first['messages'] as List,
        {
          'role': 'assistant',
          'content': [search],
        },
        {
          'role': 'assistant',
          'content': [result, preface],
        },
      ],
    });
    final response = log.events.singleWhere(
      (e) => e['type'] == 'modelResponded',
    );
    expect(response['content'], 'Found it.');
    expect(response['rawStopReason'], 'end_turn');
    expect(response['usage'], containsPair('inputTokens', 30));
    expect(response['usage'], containsPair('outputTokens', 9));
    expect(response['citations'], [
      {'provider': 'anthropic', 'data': citation},
    ]);
  });

  test(
    'SSE resumes signed blocks in order and preserves them for a client tool',
    () async {
      final bodies = <Json>[];
      final paths = <String>[];
      final client = AnthropicClient(
        'm',
        '',
        (path, headers, body, stream, cancel) {
          paths.add(path);
          bodies.add(body);
          return Stream.fromIterable([
            {
              'type': 'message_start',
              'message': {
                'usage': {
                  'input_tokens': 8,
                  'cache_read_input_tokens': 2,
                  'output_tokens': 1,
                },
              },
            },
            if (bodies.length == 1) ...[
              ...block(
                0,
                {'type': 'thinking', 'thinking': ''},
                [
                  {'type': 'thinking_delta', 'thinking': 'look'},
                  {'type': 'signature_delta', 'signature': 'sig'},
                ],
              ),
              ...block(
                1,
                {...search, 'input': {}},
                [
                  {'type': 'input_json_delta', 'partial_json': '{"query":'},
                  {'type': 'input_json_delta', 'partial_json': '"news"}'},
                ],
              ),
              ...block(2, result),
              ...block(
                3,
                {'type': 'text', 'text': ''},
                [
                  {'type': 'text_delta', 'text': 'Found '},
                  {'type': 'citations_delta', 'citation': citation},
                ],
              ),
              ...end('pause_turn'),
            ] else ...[
              ...block(0, answer),
              ...block(1, call),
              ...end('tool_use'),
            ],
          ]);
        },
        true,
        4096,
        webSearch: true,
        endpointPath: 'custom/messages',
        thinkingLevel: ThinkingLevel.low,
      );
      final assembler = ResponseAssembler();
      final history = <Json>[
        {'role': 'user', 'text': 'news'},
      ];
      final tools = <String, Json>{
        'lookup': {'type': 'object'},
      };
      await for (final event in client.stream(history, tools, Cancellation())) {
        assembler.add(event);
      }
      expect(paths, ['custom/messages', 'custom/messages']);
      final paused = [
        {'type': 'thinking', 'thinking': 'look', 'signature': 'sig'},
        search,
        result,
        preface,
      ];
      expect(bodies.last, {
        ...bodies.first,
        'messages': [
          ...bodies.first['messages'] as List,
          {'role': 'assistant', 'content': paused},
        ],
      });
      expect(assembler.finish().calls.single.name, 'lookup');
      expect(assembler.text.toString(), 'Found it.');
      expect(assembler.usage, {
        'inputTokens': 20,
        'cachedInputTokens': 4,
        'outputTokens': 6,
      });
      expect(assembler.citations.single['data'], citation);
      final next = client.request([
        ...history,
        {
          'role': 'assistant',
          'preamble': assembler.text.toString(),
          'continuation': {
            'adapter': client.adapter,
            'data': assembler.terminal!.continuation,
          },
          'calls': [
            {'name': 'lookup', 'providerId': 'c', 'arguments': {}},
          ],
        },
        {
          'role': 'tool',
          'providerId': 'c',
          'result': {'status': 'ok'},
        },
      ], tools);
      expect(next['messages'][1]['content'], [...paused, answer, call]);
    },
  );

  test('repeated pauses stop with an incomplete reply', () async {
    var requests = 0;
    final client = AnthropicClient(
      'm',
      '',
      (p, h, b, s, c) {
        requests++;
        return Stream.value(message('pause_turn', [search]));
      },
      false,
      null,
      webSearch: true,
    );
    final assembler = ResponseAssembler();
    await for (final event in client.stream([], {}, Cancellation())) {
      assembler.add(event);
    }
    expect(requests, 4);
    expect(assembler.finish().kind, 'incomplete');
    expect(assembler.terminal!.raw, 'pause_turn');
  });

  test('a truncated resumed stream cannot finalize the paused text', () async {
    var requests = 0;
    final client = AnthropicClient(
      'm',
      '',
      (p, h, b, s, c) => Stream.fromIterable([
        if (++requests == 1) ...[
          ...block(0, preface),
          ...end('pause_turn'),
        ] else
          ...block(0, answer),
      ]),
      true,
      null,
      webSearch: true,
    );
    final assembler = ResponseAssembler();
    await expectLater(
      client.stream([], {}, Cancellation()).forEach(assembler.add),
      throwsA(
        isA<ModelError>().having((e) => e.kind, 'kind', 'truncatedStream'),
      ),
    );
    expect(requests, 2);
    expect(assembler.terminal, isNull);
  });

  for (final (label, content, error) in [
    ('cancellation', [search], 'cancelled'),
    ('client tool in paused response', [search, call], 'protocol'),
    ('empty pause', <Json>[], 'protocol'),
  ]) {
    test('no follow-up request after $label', () async {
      var requests = 0;
      final client = AnthropicClient(
        'm',
        '',
        (p, h, b, s, c) async* {
          requests++;
          yield message('pause_turn', content);
          if (error == 'cancelled') c.cancel();
        },
        false,
        null,
        webSearch: true,
      );
      await expectLater(
        client.stream([], {}, Cancellation()).toList(),
        throwsA(isA<ModelError>().having((e) => e.kind, 'kind', error)),
      );
      expect(requests, 1);
    });
  }
}
