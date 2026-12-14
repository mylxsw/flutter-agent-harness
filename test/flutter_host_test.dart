import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/harness.dart';
import 'package:flutter_agent_harness/http_io.dart';
import 'package:flutter_agent_harness/policy_host.dart' show createPolicy;
import 'package:flutter_agent_harness/providers/anthropic.dart';
import 'package:flutter_agent_harness/providers/gemini.dart';
import 'package:flutter_agent_harness/providers/openai_chat.dart';
import 'package:flutter_agent_harness/providers/openai_responses.dart';
import 'package:test/test.dart';

Stream<Json> noWire(
  String _,
  Map<String, String> _,
  Json _,
  bool _,
  Cancellation _,
) => throw StateError('Unexpected request');

Json summary(String text) => {
  'type': 'reasoning',
  'encrypted_content': 'opaque-reasoning',
  'summary': [
    {'type': 'summary_text', 'text': text},
  ],
};

Future<String> thoughts(WireClient client, List<Json> frames) async =>
    (await client
            .decode(Stream.fromIterable(frames))
            .where((delta) => delta is ThinkingDelta)
            .cast<ThinkingDelta>()
            .map((delta) => delta.text)
            .toList())
        .join();

void main() {
  test('provider request options, empty tools and budget precedence', () {
    final anthropic = AnthropicClient(
      'claude-sonnet',
      '',
      noWire,
      true,
      1500,
      thinkingLevel: ThinkingLevel.high,
      thinkingBudget: 2000,
    );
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
    GeminiClient gemini(String model, {int? budget}) => GeminiClient(
      model,
      '',
      noWire,
      true,
      null,
      thinkingLevel: ThinkingLevel.medium,
      thinkingBudget: budget,
    );
    Json? config(GeminiClient client) =>
        client.request([], {})['generationConfig']['thinkingConfig'];

    for (final client in [
      anthropic,
      chat,
      responses,
      gemini('gemini-3.1-pro-preview'),
    ]) {
      final request = client.request([], {});
      expect(
        request.keys,
        isNot(contains(anyOf('tools', 'toolConfig', 'parallel_tool_calls'))),
      );
      expect(
        client.request([], {
          'lookup': {'type': 'object'},
        }),
        contains('tools'),
      );
    }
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
    expect(chat.request([], {}), containsPair('reasoning_effort', 'low'));
    expect(chat.request([], {}), isNot(contains('stream_options')));
    expect(responses.request([], {})['reasoning'], {
      'effort': 'medium',
      'summary': 'auto',
    });
    expect(config(gemini('gemini-3.1-pro-preview')), {
      'includeThoughts': true,
      'thinkingLevel': 'MEDIUM',
    });
    expect(config(gemini('gemini-3-pro-preview'))?['thinkingLevel'], 'HIGH');
    expect(
      config(gemini('gemini-2.5-flash', budget: 512))?['thinkingBudget'],
      512,
    );
    for (final model in [
      'gemini-2.0-flash',
      'gemini-2.5-flash-image',
      'gemini-3-pro-image-preview',
    ]) {
      expect(config(gemini(model)), isNull);
    }
    expect(
      config(GeminiClient('gemini-3.1-pro-preview', '', noWire, true, null)),
      isNull,
    );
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
    'explicit thought fields decode while opaque continuation stays separate',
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

      for (final stream in [false, true]) {
        final gemini = GeminiClient(
          'gemini-3.1-pro-preview',
          '',
          noWire,
          stream,
          null,
        );
        expect(
          await thoughts(gemini, [
            {
              'candidates': [
                {
                  'finishReason': 'STOP',
                  'content': {
                    'parts': [
                      {
                        'thought': true,
                        'text': 'gemini thought',
                        'thoughtSignature': 'opaque-gemini',
                      },
                      {'text': 'answer'},
                    ],
                  },
                },
              ],
            },
          ]),
          'gemini thought',
        );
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

  group('public MCP probe', () {
    late Directory workspace;
    late HarnessPolicy policy;
    late LocalCapabilities capabilities;
    const token = 'synthetic-mcp-credential';
    setUp(() {
      workspace = Directory.systemTemp.createTempSync('host-mcp');
      addTearDown(() => workspace.deleteSync(recursive: true));
      policy = createPolicy(
        PolicyOptions(),
        Workspace(workspace),
        null,
        workspace,
        [],
        (_) {},
      );
      capabilities = LocalCapabilities(
        {
          'mcp': {
            'preserved': {'command': 'unused'},
          },
        },
        environment: {'TOKEN': token},
      );
      addTearDown(capabilities.close);
    });

    test(
      'stdio returns descriptors without registering or invoking tools',
      () async {
        File(
          'test/fixtures/mcp_probe.sh',
        ).copySync('${workspace.path}/probe.sh');
        final server = <String, dynamic>{
          'type': 'stdio',
          'command': 'sh',
          'args': ['probe.sh'],
        };
        expect(await capabilities.probeMcpServer(server, policy: policy), [
          {
            'name': 'count',
            'description': 'Count records',
            'inputSchema': {'type': 'object'},
          },
        ]);
        expect(File('${workspace.path}/probe.trace').readAsLinesSync(), [
          'started',
          'initialize',
          'initialized',
          'list',
          'closed',
        ]);
        expect(server['args'], ['probe.sh']);
        expect(capabilities.configuration['mcp'].keys, ['preserved']);
      },
      skip: Platform.isWindows ? 'POSIX stdio fixture' : false,
    );

    for (final (legacy, timeOut) in [
      (false, false),
      (true, false),
      (false, true),
    ]) {
      test(
        legacy
            ? 'legacy SSE starts with GET'
            : timeOut
            ? 'timeout closes negotiated HTTP session'
            : 'Streamable HTTP lists and closes session',
        () async {
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => server.close(force: true));
          HttpResponse? events;
          final methods = <String>[];
          var ended = false;
          server.listen((request) async {
            final response = request.response;
            expect(request.headers.value('authorization'), 'Bearer $token');
            if (request.method == 'GET') {
              if (!legacy) {
                response.statusCode = 405;
                await response.close();
                return;
              }
              methods.add('GET');
              events = response;
              response.bufferOutput = false;
              response.headers.contentType = ContentType(
                'text',
                'event-stream',
              );
              response.write('event: endpoint\ndata: /messages\n\n');
              await response.flush();
              return;
            }
            if (request.method == 'DELETE') {
              expect(request.headers.value('mcp-session-id'), 'probe-1');
              ended = true;
              await response.close();
              return;
            }
            expect(request.uri.path, legacy ? '/messages' : '/mcp');
            final msg =
                jsonDecode(await utf8.decoder.bind(request).join()) as Json;
            final method = msg['method'] as String;
            methods.add(method);
            if (!msg.containsKey('id')) {
              response.statusCode = 202;
              await response.close();
              return;
            }
            if (method == 'tools/list' && timeOut) return;
            final result = switch (method) {
              'initialize' => {
                'protocolVersion': legacy ? '2024-11-05' : '2025-06-18',
                'capabilities': {'tools': {}},
              },
              'tools/list' => {
                'tools': [
                  {
                    'name': 'list',
                    'description': 'echo $token',
                    'inputSchema': {'type': 'object'},
                  },
                ],
              },
              _ => throw StateError('Unexpected MCP method'),
            };
            final data = jsonEncode({
              'jsonrpc': '2.0',
              'id': msg['id'],
              'result': result,
            });
            if (legacy) {
              response.statusCode = 202;
              await response.close();
              events!.write('event: message\ndata: $data\n\n');
              await events!.flush();
            } else {
              if (method == 'initialize')
                response.headers.set('mcp-session-id', 'probe-1');
              response.headers.contentType = ContentType.json;
              response.write(data);
              await response.close();
            }
          });

          final probe = capabilities.probeMcpServer(
            {
              'type': legacy ? 'sse' : 'streamable-http',
              'url': 'http://127.0.0.1:${server.port}/mcp',
              'secretEnv': ['TOKEN'],
              'headers': {'Authorization': r'Bearer ${TOKEN}'},
            },
            policy: policy,
            timeout: timeOut
                ? const Duration(milliseconds: 400)
                : const Duration(seconds: 5),
          );
          if (timeOut) {
            await expectLater(
              probe,
              throwsA(
                isA<ToolFailure>().having(
                  (e) => e.reason,
                  'reason',
                  'mcpTimeout',
                ),
              ),
            );
          } else {
            expect(await probe, [
              {
                'name': 'list',
                'description': 'echo [redacted]',
                'inputSchema': {'type': 'object'},
              },
            ]);
          }
          expect(methods, [
            if (legacy) 'GET',
            'initialize',
            'notifications/initialized',
            'tools/list',
          ]);
          expect(ended, !legacy);
        },
      );
    }
  });
}
