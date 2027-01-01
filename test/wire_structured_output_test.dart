import 'dart:convert';

import 'package:flutter_agent_harness/harness.dart';
import 'package:flutter_agent_harness/providers/anthropic.dart';
import 'package:flutter_agent_harness/providers/gemini.dart';
import 'package:flutter_agent_harness/providers/openai_chat.dart';
import 'package:flutter_agent_harness/providers/openai_responses.dart';
import 'package:test/test.dart';

const _schema = {
  'type': 'object',
  'properties': {
    'answer': {'type': 'integer'},
  },
  'required': ['answer'],
  'additionalProperties': false,
};
const _valid = '{"answer":42}';

enum _Stop { done, truncated, refused }

final _providers = <String, WireAdapter>{
  'openai-responses': OpenAiResponsesClient.new,
  'openai-chat': OpenAiChatClient.new,
  'anthropic': AnthropicClient.new,
  'gemini': GeminiClient.new,
};

Object? _format(String adapter, Json body) => switch (adapter) {
  'openai-responses' => body['text']?['format'],
  'openai-chat' => body['response_format'],
  'anthropic' => body['output_config']?['format'],
  'gemini' => body['generationConfig']?['responseJsonSchema'],
  _ => throw StateError('Unexpected adapter'),
};

Object _expectedFormat(String adapter) => switch (adapter) {
  'openai-responses' => {
    'type': 'json_schema',
    'name': 'structured_output',
    'strict': true,
    'schema': _schema,
  },
  'openai-chat' => {
    'type': 'json_schema',
    'json_schema': {
      'name': 'structured_output',
      'strict': true,
      'schema': _schema,
    },
  },
  'anthropic' => {'type': 'json_schema', 'schema': _schema},
  'gemini' => _schema,
  _ => throw StateError('Unexpected adapter'),
};

List<Json> _frames(String adapter, bool streaming, String text, _Stop stop) {
  final truncated = stop == _Stop.truncated, refused = stop == _Stop.refused;
  switch (adapter) {
    case 'openai-responses':
      final response = {
        'status': truncated ? 'incomplete' : 'completed',
        if (truncated) 'incomplete_details': {'reason': 'max_output_tokens'},
        'output': [
          {
            'type': 'message',
            'content': [
              {'type': 'output_text', 'text': text},
              if (refused) {'type': 'refusal', 'refusal': 'Refused'},
            ],
          },
        ],
      };
      if (!streaming) return [response];
      return [
        {'type': 'response.output_text.delta', 'delta': text},
        {
          'type': truncated ? 'response.incomplete' : 'response.completed',
          'response': response,
        },
      ];
    case 'openai-chat':
      return [
        {
          'choices': [
            {
              'index': 0,
              (streaming ? 'delta' : 'message'): {
                'content': text,
                if (refused) 'refusal': 'Refused',
              },
              'finish_reason': truncated ? 'length' : 'stop',
            },
          ],
        },
      ];
    case 'anthropic':
      final reason = truncated
          ? 'max_tokens'
          : refused
          ? 'refusal'
          : 'end_turn';
      if (!streaming) {
        return [
          {
            'type': 'message',
            'content': [
              {'type': 'text', 'text': text},
            ],
            'stop_reason': reason,
          },
        ];
      }
      return [
        {
          'type': 'content_block_delta',
          'index': 0,
          'delta': {'type': 'text_delta', 'text': text},
        },
        {
          'type': 'message_delta',
          'delta': {'stop_reason': reason},
        },
        {'type': 'message_stop'},
      ];
    case 'gemini':
      return [
        {
          'candidates': [
            {
              'content': {
                'parts': [
                  {'text': text},
                ],
              },
              'finishReason': truncated
                  ? 'MAX_TOKENS'
                  : refused
                  ? 'SAFETY'
                  : 'STOP',
            },
          ],
        },
      ];
    default:
      throw StateError('Unexpected adapter');
  }
}

const _responseCall = {
  'id': 'item-1',
  'type': 'function_call',
  'call_id': 'write-1',
  'name': 'record',
  'arguments': '{}',
  'status': 'completed',
};

Json _completedResponse(List<Json> output) => {
  'type': 'response.completed',
  'response': {'status': 'completed', 'output': output},
};

List<Json> _streamedCall(
  Json finalCall, {
  Json? done,
  String addedStatus = 'in_progress',
}) => [
  {
    'type': 'response.output_item.added',
    'output_index': 0,
    'item': {..._responseCall, 'arguments': '', 'status': addedStatus},
  },
  {
    'type': 'response.function_call_arguments.delta',
    'output_index': 0,
    'item_id': 'item-1',
    'delta': '{}',
  },
  {
    'type': 'response.function_call_arguments.done',
    'output_index': 0,
    'item_id': 'item-1',
    'arguments': '{}',
  },
  if (done != null)
    {'type': 'response.output_item.done', 'output_index': 0, 'item': done},
  _completedResponse([finalCall]),
];

void main() {
  for (final MapEntry(key: adapter, value: build) in _providers.entries) {
    for (final streaming in [false, true]) {
      group('$adapter ${streaming ? 'streaming' : 'single response'}', () {
        test(
          'sends native constraints with tools, preserving request scope',
          () async {
            final requests = <Json>[];
            final client = build(
              'fixture',
              '',
              (_, _, body, stream, _) {
                expect(stream, streaming);
                requests.add(body);
                return Stream.fromIterable(
                  _frames(adapter, stream, _valid, _Stop.done),
                );
              },
              streaming,
              100,
            );
            final result = await generateStructured(
              'extract',
              client: client,
              schema: _schema,
              tools: {
                'lookup': Tool(
                  (_) => fail('Provider returned a final answer'),
                  schema: {'type': 'object'},
                ),
              },
            );
            expect(
              result,
              isA<StructuredSuccess<Object?>>().having(
                (r) => r.value,
                'value',
                {'answer': 42},
              ),
            );
            final request = requests.single;
            expect(_format(adapter, request), _expectedFormat(adapter));
            expect(request['tools'], isNotEmpty);
            if (adapter == 'gemini') {
              expect(
                request['generationConfig']['responseMimeType'],
                'application/json',
              );
              expect(
                request['generationConfig'],
                isNot(contains('responseSchema')),
              );
            }
            await client
                .stream(
                  [
                    {'role': 'user', 'text': 'plain'},
                  ],
                  {},
                  Cancellation(),
                )
                .drain<void>();
            expect(_format(adapter, requests.last), isNull);
            expect(jsonEncode(requests.last), isNot(contains('JSON Schema')));
          },
        );

        test(
          'rejects native refusals and token-limited final responses',
          () async {
            for (final stop in [_Stop.refused, _Stop.truncated]) {
              var requests = 0;
              final client = build(
                'fixture',
                '',
                (_, _, _, stream, _) {
                  requests++;
                  // A valid JSON prefix still must not pass an incomplete stop.
                  return Stream.fromIterable(
                    _frames(adapter, stream, _valid, stop),
                  );
                },
                streaming,
                100,
              );
              final result = await generateStructured(
                'extract',
                client: client,
                schema: _schema,
                maxOutputRepairs: stop == _Stop.refused ? 2 : 0,
              );
              expect(
                result,
                isA<StructuredFailure<Object?>>().having(
                  (r) => r.kind,
                  'kind',
                  stop == _Stop.refused
                      ? StructuredFailureKind.refused
                      : StructuredFailureKind.incomplete,
                ),
              );
              expect(requests, 1);
            }
          },
        );

        test(
          'falls back after native output is malformed or fails validation',
          () async {
            for (final bad in ['{"answer":', '{"answer":"wrong type"}']) {
              final requests = <Json>[];
              final client = build(
                'fixture',
                '',
                (_, _, body, stream, _) {
                  requests.add(body);
                  return Stream.fromIterable(
                    _frames(
                      adapter,
                      stream,
                      requests.length == 1 ? bad : _valid,
                      _Stop.done,
                    ),
                  );
                },
                streaming,
                100,
              );
              final result = await generateStructured(
                'extract',
                client: client,
                schema: _schema,
                maxOutputRepairs: 1,
              );
              expect(result, isA<StructuredSuccess<Object?>>());
              expect(requests, hasLength(2));
              expect(
                _format(adapter, requests.first),
                _expectedFormat(adapter),
              );
              expect(_format(adapter, requests.last), isNull);
              expect(
                jsonEncode(requests.last),
                contains('Correct the previous final answer'),
              );
            }
          },
        );
      });
    }
  }

  test('negotiates rejected native format without rerunning a tool', () async {
    final requests = <Json>[];
    var executions = 0;
    final client = OpenAiChatClient(
      'local-model',
      '',
      (_, _, body, _, _) {
        requests.add(body);
        if (requests.length == 1) {
          return Stream.value({
            'choices': [
              {
                'index': 0,
                'message': {
                  'tool_calls': [
                    {
                      'id': 'lookup-1',
                      'type': 'function',
                      'function': {'name': 'lookup', 'arguments': '{}'},
                    },
                  ],
                },
                'finish_reason': 'tool_calls',
              },
            ],
          });
        }
        final toolMessages = (body['messages'] as List).where(
          (message) => message['role'] == 'tool',
        );
        expect(toolMessages.single['tool_call_id'], 'lookup-1');
        if (_format('openai-chat', body) != null) {
          return Stream.error(
            HttpStatusError('invalidRequest', {
              'code': 'unsupported_parameter',
            }, httpStatus: 400),
          );
        }
        return Stream.fromIterable(
          _frames('openai-chat', false, _valid, _Stop.done),
        );
      },
      false,
      100,
    );
    final result = await generateStructured(
      'extract',
      client: client,
      schema: _schema,
      tools: {
        'lookup': Tool((_) {
          executions++;
          return {'answer': 42};
        }),
      },
      maxOutputRepairs: 0,
    );
    expect(result, isA<StructuredSuccess<Object?>>());
    expect(executions, 1);
    expect(requests.map((r) => _format('openai-chat', r)), [
      _expectedFormat('openai-chat'),
      _expectedFormat('openai-chat'),
      null,
    ]);
  });

  test('retries a token-limited native answer with concise feedback', () async {
    final requests = <Json>[];
    final client = OpenAiResponsesClient(
      'fixture',
      '',
      (_, _, body, _, _) {
        requests.add(body);
        return Stream.fromIterable(
          _frames(
            'openai-responses',
            false,
            _valid,
            requests.length == 1 ? _Stop.truncated : _Stop.done,
          ),
        );
      },
      false,
      100,
    );
    final result = await generateStructured(
      'extract',
      client: client,
      schema: _schema,
      maxOutputRepairs: 1,
    );
    expect(result, isA<StructuredSuccess<Object?>>());
    expect(requests, hasLength(2));
    expect(jsonEncode(requests.last), contains('Produce a shorter JSON value'));
  });

  test(
    'Responses incomplete terminal without details stays incomplete',
    () async {
      final client = OpenAiResponsesClient(
        'fixture',
        '',
        (_, _, _, _, _) {
          return Stream.fromIterable([
            {'type': 'response.output_text.delta', 'delta': _valid},
            {
              'type': 'response.incomplete',
              'response': {'status': 'incomplete'},
            },
          ]);
        },
        true,
        100,
      );
      expect(
        await generateStructured('extract', client: client, schema: _schema),
        isA<StructuredFailure<Object?>>().having(
          (r) => r.kind,
          'kind',
          StructuredFailureKind.incomplete,
        ),
      );
    },
  );

  for (final (name, extra, status, output, expected) in [
    (
      'completed snapshot contradicts a valid prefix',
      <Json>[],
      'completed',
      '421',
      StructuredFailureKind.runFailed,
    ),
    (
      'completed text event contradicts a valid prefix',
      <Json>[
        {'type': 'response.output_text.done', 'text': '421'},
      ],
      'completed',
      '42',
      StructuredFailureKind.runFailed,
    ),
    (
      'nested status is incomplete',
      <Json>[],
      'incomplete',
      '42',
      StructuredFailureKind.incomplete,
    ),
    (
      'added message is incomplete',
      <Json>[
        {
          'type': 'response.output_item.added',
          'item': {'type': 'message', 'status': 'incomplete'},
        },
      ],
      'completed',
      '42',
      StructuredFailureKind.incomplete,
    ),
    (
      'done message is incomplete',
      <Json>[
        {
          'type': 'response.output_item.done',
          'item': {
            'type': 'message',
            'status': 'incomplete',
            'content': [
              {'type': 'output_text', 'text': '42'},
            ],
          },
        },
      ],
      'completed',
      '42',
      StructuredFailureKind.incomplete,
    ),
    (
      'refusal done event is retained',
      <Json>[
        {'type': 'response.refusal.done', 'refusal': 'Refused'},
      ],
      'completed',
      '42',
      StructuredFailureKind.refused,
    ),
  ]) {
    test('Responses $name', () async {
      final client = OpenAiResponsesClient(
        'fixture',
        '',
        (_, _, _, _, _) {
          return Stream.fromIterable([
            {'type': 'response.output_text.delta', 'delta': '42'},
            ...extra,
            {
              'type': 'response.completed',
              'response': {
                'status': status,
                'output': [
                  {
                    'type': 'message',
                    'content': [
                      {'type': 'output_text', 'text': output},
                    ],
                  },
                ],
              },
            },
          ]);
        },
        true,
        100,
      );
      expect(
        await generateStructured(
          'extract',
          client: client,
          schema: {'type': 'integer'},
          maxTurns: 1,
        ),
        isA<StructuredFailure<Object?>>().having(
          (r) => r.kind,
          'kind',
          expected,
        ),
      );
    });
  }

  test('nonstream Responses rejects an incomplete message', () async {
    final client = OpenAiResponsesClient(
      'fixture',
      '',
      (_, _, _, _, _) {
        return Stream.value({
          'status': 'completed',
          'output': [
            {
              'type': 'message',
              'status': 'incomplete',
              'content': [
                {'type': 'output_text', 'text': '42'},
              ],
            },
          ],
        });
      },
      false,
      100,
    );
    expect(
      await generateStructured(
        'extract',
        client: client,
        schema: {'type': 'integer'},
        maxTurns: 1,
      ),
      isA<StructuredFailure<Object?>>().having(
        (result) => result.kind,
        'kind',
        StructuredFailureKind.incomplete,
      ),
    );
  });

  for (final late in [false, true]) {
    test(
      'Responses rejects refusal evidence ${late ? 'after terminal' : 'in an added part'}',
      () async {
        final refusal = late
            ? {'type': 'response.refusal.done', 'refusal': 'Refused'}
            : {
                'type': 'response.content_part.added',
                'part': {'type': 'refusal', 'refusal': ''},
              };
        final client = OpenAiResponsesClient(
          'fixture',
          '',
          (_, _, _, _, _) {
            return Stream.fromIterable([
              if (!late) refusal,
              ..._frames('openai-responses', true, _valid, _Stop.done),
              if (late) refusal,
            ]);
          },
          true,
          100,
        );
        expect(
          await generateStructured(
            'extract',
            client: client,
            schema: _schema,
            maxTurns: 1,
          ),
          isA<StructuredFailure<Object?>>().having(
            (result) => result.kind,
            'kind',
            late
                ? StructuredFailureKind.runFailed
                : StructuredFailureKind.refused,
          ),
        );
      },
    );
  }

  test('Responses rejects a snapshot that drops an observed message', () async {
    const message = {
      'type': 'message',
      'content': [
        {'type': 'output_text', 'text': '42'},
      ],
    };
    final client = OpenAiResponsesClient(
      'fixture',
      '',
      (_, _, _, _, _) {
        return Stream.fromIterable([
          {
            'type': 'response.output_item.added',
            'output_index': 1,
            'item': {
              'type': 'message',
              'id': 'missing',
              'status': 'in_progress',
            },
          },
          {
            'type': 'response.output_text.delta',
            'output_index': 0,
            'delta': '42',
          },
          _completedResponse([message]),
        ]);
      },
      true,
      100,
    );
    expect(
      await generateStructured(
        'extract',
        client: client,
        schema: {'type': 'integer'},
        maxTurns: 1,
      ),
      isA<StructuredFailure<Object?>>().having(
        (failure) => failure.reason,
        'reason',
        'protocol',
      ),
    );
  });

  test(
    'Responses accepts omitted optional item IDs and normal transitions',
    () async {
      final finalItem = Map<String, dynamic>.of(_responseCall)..remove('id');
      final frames = _streamedCall(finalItem);
      frames[1].remove('item_id');
      frames[2].remove('item_id');
      var requests = 0, effects = 0, approvals = 0;
      final client = OpenAiResponsesClient(
        'fixture',
        '',
        (_, _, _, _, _) {
          return Stream.fromIterable(
            ++requests == 1
                ? frames
                : _frames('openai-responses', true, _valid, _Stop.done),
          );
        },
        true,
        100,
      );
      final result = await generateStructured(
        'extract',
        client: client,
        schema: _schema,
        tools: {
          'record': Tool((_) => {'effect': ++effects}, diff: (_) => 'record'),
        },
        approve: (_) async {
          approvals++;
          return true;
        },
      );
      expect(result, isA<StructuredSuccess<Object?>>());
      expect((requests, approvals, effects), (2, 1, 1));
    },
  );

  List<Json> withArgumentItemId(Object? id) {
    final frames = _streamedCall(_responseCall);
    frames[1]['item_id'] = id;
    return frames;
  }

  for (final (name, frames, streaming) in [
    (
      'incomplete nonstream call',
      <Json>[
        {
          'status': 'completed',
          'output': [
            {..._responseCall, 'status': 'incomplete'},
          ],
        },
      ],
      false,
    ),
    (
      'incomplete added call',
      _streamedCall(_responseCall, addedStatus: 'incomplete'),
      true,
    ),
    (
      'done item changes a call to a message',
      _streamedCall(
        _responseCall,
        done: {
          'type': 'message',
          'id': _responseCall['id'],
          'status': 'completed',
          'content': [],
        },
      ),
      true,
    ),
    (
      'snapshot changes an observed item ID',
      _streamedCall({..._responseCall, 'id': 'different-item'}),
      true,
    ),
    (
      'incomplete final call',
      _streamedCall({..._responseCall, 'status': 'incomplete'}),
      true,
    ),
    (
      'incomplete done call',
      _streamedCall(
        _responseCall,
        done: {..._responseCall, 'status': 'incomplete'},
      ),
      true,
    ),
    (
      'changed final arguments',
      _streamedCall({..._responseCall, 'arguments': '{"a":1}'}),
      true,
    ),
    (
      'changed final call ID',
      _streamedCall({..._responseCall, 'call_id': 'different'}),
      true,
    ),
    (
      'changed done name',
      _streamedCall(
        _responseCall,
        done: {..._responseCall, 'name': 'different'},
      ),
      true,
    ),
    for (final invalid in [null, '', 42]) ...[
      (
        'argument item ID explicitly set to $invalid',
        withArgumentItemId(invalid),
        true,
      ),
      (
        'final item ID explicitly set to $invalid',
        _streamedCall({..._responseCall, 'id': invalid}),
        true,
      ),
    ],
    (
      'reasoning summary addressed to a function call',
      [
        ..._streamedCall(_responseCall).take(3),
        {
          'type': 'response.reasoning_summary_text.delta',
          'output_index': 0,
          'item_id': 'item-1',
          'summary_index': 0,
          'delta': 'contradiction',
        },
        _completedResponse([_responseCall]),
      ],
      true,
    ),
    (
      'incomplete reasoning in the completed snapshot',
      [
        ..._streamedCall(_responseCall).take(3),
        _completedResponse([
          _responseCall,
          {'type': 'reasoning', 'id': 'reason-1', 'status': 'incomplete'},
        ]),
      ],
      true,
    ),
    (
      'incomplete reasoning in a single response',
      <Json>[
        {
          'status': 'completed',
          'output': [
            _responseCall,
            {'type': 'reasoning', 'id': 'reason-1', 'status': 'incomplete'},
          ],
        },
      ],
      false,
    ),
    (
      'final snapshot drops addressed reasoning',
      [
        ..._streamedCall(_responseCall).take(3),
        {
          'type': 'response.reasoning_summary_part.added',
          'output_index': 1,
          'item_id': 'reason-1',
        },
        _completedResponse([_responseCall]),
      ],
      true,
    ),
    (
      'missing final call',
      [..._streamedCall(_responseCall).take(3), _completedResponse([])],
      true,
    ),
  ]) {
    test('Responses blocks $name before approval', () async {
      var approvals = 0, effects = 0;
      final client = OpenAiResponsesClient(
        'fixture',
        '',
        (_, _, _, _, _) {
          return Stream.fromIterable(frames);
        },
        streaming,
        100,
      );
      final result = await generateStructured(
        'extract',
        client: client,
        schema: _schema,
        maxTurns: 1,
        tools: {
          'record': Tool((_) => {'effect': ++effects}, diff: (_) => 'record'),
        },
        approve: (_) async {
          approvals++;
          return true;
        },
      );
      expect(result, isA<StructuredFailure<Object?>>());
      expect((approvals, effects), (0, 0));
    });
  }

  for (final transient in [false, true]) {
    test(
      'Responses ${transient ? 'transport' : 'protocol'} retry cannot repeat a write',
      () async {
        var requests = 0, effects = 0, approvals = 0;
        final client = OpenAiResponsesClient(
          'fixture',
          '',
          (_, _, _, _, _) {
            switch (++requests) {
              case 1 || 3:
                return Stream.fromIterable(
                  _streamedCall(_responseCall, done: _responseCall),
                );
              case 2 when transient:
                return Stream.error(
                  const ModelError('transient', retryAfter: Duration.zero),
                );
              case 2:
                return Stream.fromIterable([
                  {'type': 'response.output_text.delta', 'delta': '4'},
                  _completedResponse([
                    {
                      'type': 'message',
                      'content': [
                        {'type': 'output_text', 'text': '42'},
                      ],
                    },
                  ]),
                ]);
              default:
                return Stream.fromIterable(
                  _frames('openai-responses', true, '42', _Stop.done),
                );
            }
          },
          true,
          100,
        );
        final result = await generateStructured(
          'extract',
          client: client,
          schema: {'type': 'integer'},
          tools: {
            'record': Tool((_) => {'effect': ++effects}, diff: (_) => 'record'),
          },
          approve: (_) async {
            approvals++;
            return true;
          },
        );
        expect(
          result,
          isA<StructuredFailure<Object?>>().having(
            (failure) => failure.reason,
            'reason',
            'replayedToolCall',
          ),
        );
        expect((requests, approvals, effects), (3, 1, 1));
      },
    );
  }

  for (final event in ['error', 'response.failed']) {
    test('Responses $event negotiates unsupported native format', () async {
      final requests = <Json>[];
      const error = {'code': 'unsupported_parameter', 'param': 'text.format'};
      final client = OpenAiResponsesClient(
        'fixture',
        '',
        (_, _, body, _, _) {
          requests.add(body);
          if (requests.length == 1) {
            return Stream.value({
              'type': event,
              if (event == 'error') ...error else 'response': {'error': error},
            });
          }
          return Stream.fromIterable(
            _frames('openai-responses', true, _valid, _Stop.done),
          );
        },
        true,
        100,
      );
      final result = await generateStructured(
        'extract',
        client: client,
        schema: _schema,
        maxOutputRepairs: 0,
      );
      expect(result, isA<StructuredSuccess<Object?>>());
      expect(requests.map((r) => _format('openai-responses', r)), [
        _expectedFormat('openai-responses'),
        null,
      ]);
    });
  }
}
