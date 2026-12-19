import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/harness.dart';
import 'package:flutter_agent_harness/http_io.dart';
import 'package:flutter_agent_harness/providers/openai_chat.dart';
import 'package:flutter_agent_harness/providers/openai_responses.dart';
import 'package:test/test.dart';

import 'support/host_wire.dart';

Json summary(String text) => {
  'type': 'reasoning',
  'encrypted_content': 'opaque-reasoning',
  'summary': [
    {'type': 'summary_text', 'text': text},
  ],
};

void main() {
  test('OpenAI request options and empty tools', () {
    final chat = OpenAiChatClient(
      'chat',
      '',
      noWire,
      true,
      null,
      thinkingLevel: ThinkingLevel.low,
      includeStreamUsage: false,
    );
    final responses = OpenAiResponsesClient(
      'responses',
      '',
      noWire,
      true,
      null,
      thinkingLevel: ThinkingLevel.medium,
    );
    expectHostToolOptions(chat);
    expectHostToolOptions(responses);
    expect(chat.request([], {}), containsPair('reasoning_effort', 'low'));
    expect(chat.request([], {}), isNot(contains('stream_options')));
    expect(responses.request([], {})['reasoning'], {
      'effort': 'medium',
      'summary': 'auto',
    });
    expect(
      OpenAiResponsesClient(
        'response',
        '',
        noWire,
        false,
        null,
      ).request([], {}),
      isNot(contains('reasoning')),
    );
  });

  test(
    'OpenAI Chat separates visible thoughts from opaque continuation',
    () async {
      for (final stream in [false, true]) {
        final chat = OpenAiChatClient('chat', '', noWire, stream, null);
        expect(
          await thoughts(chat, [
            {
              'choices': [
                {
                  (stream ? 'delta' : 'message'): {
                    (stream ? 'reasoning_content' : 'reasoning'):
                        'chat thought',
                    'content': null,
                  },
                  'finish_reason': 'stop',
                },
              ],
            },
          ]),
          'chat thought',
        );
      }
    },
  );

  test(
    'Responses summaries use per-part fallback and do not repeat final text',
    () async {
      final responses = OpenAiResponsesClient(
        'response',
        '',
        noWire,
        true,
        null,
      );
      expect(
        await thoughts(responses, [
          {
            'type': 'response.reasoning_summary_text.delta',
            'output_index': 0,
            'summary_index': 0,
            'delta': 'part ',
          },
          {
            'type': 'response.reasoning_summary_text.done',
            'output_index': 0,
            'summary_index': 0,
            'text': 'part one',
          },
          {
            'type': 'response.output_item.done',
            'output_index': 0,
            'item': summary('part one'),
          },
          {
            'type': 'response.completed',
            'response': {
              'output': [summary('part one'), summary(' fallback')],
            },
          },
        ]),
        'part one fallback',
      );
      expect(
        await thoughts(
          OpenAiResponsesClient('response', '', noWire, false, null),
          [
            {
              'output': [summary('plain summary')],
              'status': 'completed',
            },
          ],
        ),
        'plain summary',
      );
    },
  );

  test('only explicitly public attribution can bypass header redaction', () {
    OpenAiChatClient client(
      Map<String, String> headers, {
      Set<String> public = const {},
    }) => OpenAiChatClient(
      'fixture',
      '',
      noWire,
      true,
      null,
      extraHeaders: headers,
      publicAttributionHeaders: public,
    );

    const headers = {
      'X-Title': 'AIdea',
      'HTTP-Referer': 'https://example.org/',
      'X-Custom-Header': 'synthetic-custom-value',
      'Authorization': 'bEaReR synthetic-auth-value',
    };
    expect(client(headers).credentialValues, containsAll(headers.values));
    expect(
      client(headers, public: {'x-title', 'Http-Referer'}).credentialValues,
      unorderedEquals([
        'synthetic-custom-value',
        'bEaReR synthetic-auth-value',
        'synthetic-auth-value',
      ]),
    );
    expect(
      client(
        {
          'X-Title': 'Basic synthetic-basic-value',
          'HTTP-Referer': 'Bearer synthetic-bearer-value',
        },
        public: {'X-Title', 'HTTP-Referer'},
      ).credentialValues,
      unorderedEquals([
        'Basic synthetic-basic-value',
        'synthetic-basic-value',
        'Bearer synthetic-bearer-value',
        'synthetic-bearer-value',
      ]),
    );
    for (final name in ['Authorization', 'Cookie', 'X-Custom-Header']) {
      expect(() => client(headers, public: {name}), throwsArgumentError);
    }
  });

  test(
    'IO endpoint preserves public attribution and masks split credential echoes',
    () async {
      const credential = 'synthetic-private-value';
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final root = Directory.systemTemp.createTempSync('flutter-host');
      addTearDown(() => root.deleteSync(recursive: true));
      final store = SessionStore(Directory('${root.path}/store'));
      final engine = HarnessEngine();
      addTearDown(engine.close);
      final session = DurableSession(
        store.create(root),
        engine: engine,
        store: store,
      );
      addTearDown(session.close);
      final paths = <String>[];
      server.listen((request) async {
        paths.add(request.uri.toString());
        expect(request.headers.value('host'), '127.0.0.1:${server.port}');
        expect(request.headers.value('authorization'), 'Bearer built-in');
        expect(request.headers.value('X-Gateway-Credential'), credential);
        expect(request.headers.value('X-Title'), 'AIdea');
        expect(request.headers.value('accept'), 'text/event-stream');
        expect(request.headers.contentType?.mimeType, 'application/json');
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        expect(body, isNot(contains('stream_options')));
        final history = (body['messages'] as List).map(
          (message) => message['content'],
        );
        if (paths.length == 2) {
          expect(
            history,
            containsAllInOrder([
              'Tell me about AIdea',
              'AIdea answer [redacted].',
              'Follow up about AIdea',
            ]),
          );
        }
        final response = request.response;
        response.headers.contentType = ContentType('text', 'event-stream');
        for (final (delta, stop) in <(Json, String?)>[
          ({'reasoning_content': 'AIdea thinking synthetic-pri'}, null),
          ({'content': 'AIdea answer synthetic-pri'}, null),
          ({'reasoning_content': 'vate-value.'}, null),
          ({'content': 'vate-value.'}, 'stop'),
        ]) {
          response.write(
            'data: ${jsonEncode({
              'choices': [
                {'delta': delta, 'finish_reason': stop},
              ],
              'usage': {'prompt_tokens': 10, 'completion_tokens': 5},
            })}\n\n',
          );
        }
        await response.close();
      });
      final client = OpenAiChatClient(
        'fixture',
        'built-in',
        ioTransport('http://127.0.0.1:${server.port}/base'),
        true,
        null,
        endpointPath: 'gateway/chat?version=2',
        includeStreamUsage: false,
        publicAttributionHeaders: const {'x-TITLE'},
        extraHeaders: {
          'AUTHORIZATION': 'cannot-replace-key',
          'hOsT': 'invalid.example',
          'Accept': 'text/plain',
          'X-Gateway-Credential': credential,
          'X-Title': 'AIdea',
        },
      );
      final thinking = <Json>[], text = <Json>[], events = <Json>[];
      final outcome = await session.submit(
        'request',
        'Tell me about AIdea',
        null,
        (_) async => false,
        client: client,
        onThinkingDelta: thinking.add,
        onDelta: text.add,
        onEvent: events.add,
      );
      expect(paths, ['/base/gateway/chat?version=2']);
      expect(outcome.status, 'completed');
      expect(outcome.answer, 'AIdea answer [redacted].');
      expect(
        thinking.every((event) => event['type'] == 'thinkingDelta'),
        isTrue,
      );
      expect(
        thinking.map((event) => event['text']).join(),
        'AIdea thinking [redacted].',
      );
      expect(text.every((event) => event['type'] == 'textDelta'), isTrue);
      expect(
        text.map((event) => event['text']).join(),
        'AIdea answer [redacted].',
      );
      expect(events.map((e) => e['type']), contains('modelUsageReported'));
      final followUp = await session.submit(
        'follow-up',
        'Follow up about AIdea',
        null,
        (_) async => false,
        client: client,
      );
      expect(followUp.answer, 'AIdea answer [redacted].');
      expect(paths, List.filled(2, '/base/gateway/chat?version=2'));
      final durable = jsonEncode((await session.read()).events);
      for (final marker in [
        credential,
        'thinkingDelta',
        'AIdea thinking [redacted]',
      ]) {
        expect(durable, isNot(contains(marker)));
      }
      for (final text in [
        'Tell me about AIdea',
        'Follow up about AIdea',
        'AIdea answer [redacted].',
      ]) {
        expect(durable, contains(text));
      }
      for (final path in [
        '//other.example/x',
        'https://other.example/x',
        r'\other.example/x',
        '/x#fragment',
      ]) {
        expect(
          () => OpenAiChatClient(
            'fixture',
            '',
            noWire,
            true,
            null,
            endpointPath: path,
          ),
          throwsFormatException,
        );
      }
    },
  );

  test(
    'tool call with null content replays thinking only in reasoning_content',
    () async {
      final log = MemoryLog();
      final display = <Json>[], approvals = <Json>[], requests = <Json>[];
      final engine = HarnessEngine();
      addTearDown(engine.close);
      Stream<Json> gateway(
        String _,
        Map<String, String> _,
        Json body,
        bool _,
        Cancellation _,
      ) async* {
        requests.add(body);
        final first = requests.length == 1;
        yield {
          'choices': [
            {
              'finish_reason': first ? 'tool_calls' : 'stop',
              'message': first
                  ? {
                      'content': null,
                      'reasoning_content': 'I should call the tool',
                      'tool_calls': [
                        {
                          'id': 'call-1',
                          'function': {
                            'name': 'update',
                            'arguments': '{"value":7}',
                          },
                        },
                      ],
                    }
                  : {'content': 'Updated.'},
            },
          ],
        };
      }

      final status = await engine.execute(
        Run(
          log: log,
          client: OpenAiChatClient('fixture', '', gateway, false, null),
          onThinkingDelta: display.add,
          approve: (proposal) async {
            approvals.add(proposal);
            return true;
          },
          tools: {
            'update': Tool((args) {
              expect(args, {'value': 7});
              return {'status': 'ok'};
            }, diff: (_) => '+7'),
          },
        ),
        'update the value',
      );
      expect(status, 'completed');
      expect(approvals.single['arguments'], {'value': 7});
      expect(
        log.events.map((row) => row['type']),
        containsAllInOrder([
          'approvalRequested',
          'approvalDecided',
          'toolStarted',
          'toolFinished',
        ]),
      );
      final call =
          (requests.last['messages'] as List).singleWhere(
                (message) => message['role'] == 'assistant',
              )
              as Json;
      expect(call, containsPair('content', null));
      expect(call, contains('tool_calls'));
      expect(call.remove('reasoning_content'), 'I should call the tool');
      expect(display.single['text'], 'I should call the tool');
      expect(
        jsonEncode([log.events, approvals, requests]),
        isNot(contains('I should call the tool')),
      );
    },
  );

  for (final streaming in [true, false]) {
    test(
      'OpenAI Chat replays only current-turn reasoning (stream: $streaming)',
      () async {
        final root = Directory.systemTemp.createTempSync('chat-reasoning');
        addTearDown(() => root.deleteSync(recursive: true));
        final store = SessionStore(Directory('${root.path}/store'));
        final engine = HarnessEngine();
        addTearDown(engine.close);
        final session = DurableSession(
          store.create(root),
          engine: engine,
          store: store,
        );
        addTearDown(session.close);

        const firstThought = '  plan\n思考 🧪\t';
        const secondThought = ' \n ';
        const alias = 'display-only thought';
        const finalThought = 'final-answer thought';
        final requests = <Json>[], display = <Json>[];
        Stream<Json> gateway(
          String _,
          Map<String, String> _,
          Json body,
          bool stream,
          Cancellation _,
        ) async* {
          expect(stream, streaming);
          requests.add(body);
          final step = requests.length;
          final usesTool = step <= 3;
          if (streaming && step == 1) {
            for (final delta in [
              {'reasoning_content': '  plan\n'},
              {'reasoning': alias},
            ]) {
              yield {
                'choices': [
                  {'delta': delta},
                ],
              };
            }
          }
          yield {
            'choices': [
              {
                'finish_reason': usesTool ? 'tool_calls' : 'stop',
                (streaming ? 'delta' : 'message'): {
                  'content': usesTool ? 'Step $step.' : 'Done.',
                  'reasoning_content': switch (step) {
                    1 => streaming ? '思考 🧪\t' : firstThought,
                    2 => secondThought,
                    3 => '',
                    _ => finalThought,
                  },
                  if (step == 3) 'reasoning': alias,
                  if (usesTool)
                    'tool_calls': [
                      {
                        'id': 'step-$step',
                        'function': {
                          'name': 'lookup',
                          'arguments': jsonEncode({'step': step}),
                        },
                      },
                    ],
                },
              },
            ],
          };
        }

        final client = OpenAiChatClient(
          'fixture',
          '',
          gateway,
          streaming,
          null,
        );
        final executed = <int>[];
        final tools = {
          'lookup': Tool((args) {
            executed.add(args['step'] as int);
            return {'status': 'ok'};
          }),
        };
        for (final (id, prompt) in [
          ('first', 'Look up three values'),
          ('next', 'This is a new turn'),
        ]) {
          final result = await session.submit(
            id,
            prompt,
            null,
            (_) async => true,
            client: client,
            tools: tools,
            maxTurns: 4,
            onThinkingDelta: display.add,
          );
          expect(result.status, 'completed');
          expect(result.answer, 'Done.');
        }

        expect(executed, [1, 2, 3]);
        expect(requests, hasLength(5));
        final reasoningByStep = [firstThought, secondThought];
        for (final (index, request) in requests.indexed) {
          final messages = (request['messages'] as List).cast<Json>();
          final assistants = messages.where((m) => m.containsKey('tool_calls'));
          expect(assistants, [
            for (var step = 1; step <= index && step <= 3; step++)
              {
                'role': 'assistant',
                'content': 'Step $step.',
                if (index < 4 && step <= reasoningByStep.length)
                  'reasoning_content': reasoningByStep[step - 1],
                'tool_calls': [
                  {
                    'id': 'step-$step',
                    'type': 'function',
                    'function': {
                      'name': 'lookup',
                      'arguments': jsonEncode({'step': step}),
                    },
                  },
                ],
              },
          ]);
          for (final message in assistants) {
            message.remove('reasoning_content');
          }
        }
        expect(
          display.map((event) => event['text']).join(),
          streaming
              ? '  plan\n${alias}思考 🧪\t$secondThought$alias$finalThought$finalThought'
              : '$firstThought$secondThought$alias$finalThought$finalThought',
        );
        final events = (await session.read()).events;
        expect(
          events.where((e) => e['continuation']?['format'] == 1),
          hasLength(2),
        );
        final encoded = jsonEncode([events, requests]);
        for (final marker in [
          'reasoning_content',
          '  plan',
          '思考',
          alias,
          finalThought,
        ]) {
          expect(encoded, isNot(contains(marker)));
        }
      },
    );
  }

  test('OpenAI Chat ignores foreign and malformed reasoning continuations', () {
    final client = OpenAiChatClient('fixture', '', noWire, false, null);
    final history = <Json>[
      {'role': 'user', 'text': 'Look up values'},
      for (final (index, continuation) in <Object?>[
        {'adapter': 'openai-responses', 'data': 'foreign thought'},
        {
          'adapter': 'openai-chat',
          'data': ['wrong shape'],
        },
        {'adapter': 'openai-chat', 'data': ''},
        'invalid continuation',
        null,
      ].indexed)
        {
          'role': 'assistant',
          'continuation': continuation,
          'calls': [
            {'providerId': 'step-$index', 'name': 'lookup', 'arguments': {}},
          ],
        },
    ];
    final request = client.request(history, {});
    expect(jsonEncode(request), isNot(contains('reasoning_content')));
  });

  test(
    'thinking-only does not complete an answer and cancellation stops delivery',
    () async {
      for (final cancel in [false, true]) {
        final cancellation = Cancellation();
        final display = <Json>[], text = <Json>[];
        final log = MemoryLog();
        var attempts = 0;
        Stream<Json> wire(
          String _,
          Map<String, String> _,
          Json _,
          bool _,
          Cancellation _,
        ) async* {
          attempts++;
          yield {
            'choices': [
              {
                'delta': {'reasoning': 'first'},
              },
            ],
          };
          yield {
            'choices': [
              {
                'delta': {'reasoning': 'second'},
                'finish_reason': 'stop',
              },
            ],
          };
        }

        final engine = HarnessEngine();
        addTearDown(engine.close);
        final status = await engine.execute(
          Run(
            client: OpenAiChatClient('fixture', '', wire, true, null),
            cancellation: cancellation,
            log: log,
            nonInteractive: true,
            onDelta: text.add,
            onThinkingDelta: (event) {
              display.add(event);
              if (cancel) cancellation.cancel();
            },
          ),
          'hello',
        );
        expect(status, cancel ? 'cancelled' : 'incomplete');
        expect(attempts, cancel ? 1 : 2);
        expect(display.map((e) => e['attemptId']).toSet(), hasLength(attempts));
        expect(display, hasLength(cancel ? 1 : 4));
        expect(text, isEmpty);
        expect(log.events.last['answer'], isNull);
      }
    },
  );
}
