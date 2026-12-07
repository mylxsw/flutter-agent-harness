// A deterministic model service for tests and terminal acceptance runs.
//
// Each path prefix plays one kind of endpoint:
//
//   /gw        OpenAI-compatible gateway with rich metadata (key gw-key)
//   /plain     the same list, but only under /plain/v1 (key gw-key)
//   /nolist    chat works, no model list: 404 (key corp-key)
//   /forbid    model list refused with 403 (key gw-key)
//   /busy      model list answers 503
//   /html      model list answers an HTML page
//   /redirect  model list redirects to /gw
//   /old       one recent model and two released over a year ago
//   /empty     an empty list
//   /local     no key needed, one model; POST /local/api/show as Ollama
//   /anthropic Anthropic list over two pages (key an-key)
//   /gemini    Gemini list (key ge-key; a wrong key gets 400 like Gemini)
//   /echo      a list that echoes the presented key in names and IDs
//              (synthetic key [echoKey])
//   /terminal  fixed chat replies, SSE, and a read-only tool call for PTY tests
//   /terminal-gemini  streamed Gemini usage split across frames
//   /project-controls  deterministic Skill and write requests for PTY tests
//
// Chat (`POST …/chat/completions`) answers "Hello from MODEL via PREFIX"
// when the prefix's key is right, else 401. A model named with "typo" is
// unknown (404); one with "notools" refuses tool definitions (400).
//
// Run it standalone with `dart run tool/model_fixture.dart LOG`: it prints
// `PORT n` and appends one JSON line per request to LOG.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

List<Map<String, Object>> geminiUsageFrames(String model, String answer) => [
  {
    'modelVersion': '$model-resolved',
    'candidates': [
      {
        'content': {
          'parts': [
            {'text': answer},
          ],
        },
        'finishReason': 'STOP',
      },
    ],
    'usageMetadata': {
      'promptTokenCount': 200,
      'candidatesTokenCount': 10,
      'cachedContentTokenCount': 0,
    },
  },
  {
    'usageMetadata': {'thoughtsTokenCount': 5},
  },
];

class ModelFixture {
  final HttpServer server;
  final requests = <Map<String, Object?>>[];
  final void Function(Map<String, Object?>)? onRequest;
  ModelFixture._(this.server, this.onRequest) {
    server.listen(_handle);
  }
  static Future<ModelFixture> start({
    void Function(Map<String, Object?>)? onRequest,
  }) async => ModelFixture._(
    await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    onRequest,
  );
  int get port => server.port;
  String url(String prefix) => 'http://127.0.0.1:$port$prefix';
  Future<void> close() => server.close(force: true);

  static const keys = {
    'gw': 'gw-key',
    'plain': 'gw-key',
    'forbid': 'gw-key',
    'nolist': 'corp-key',
    'anthropic': 'an-key',
    'gemini': 'ge-key',
    'echo': echoKey,
  };

  /// A synthetic credential, never a real one.
  static const echoKey = 'sk-echo-synthetic-0000111122223333';

  /// Release dates relative to today, so "older than a year" stays true
  /// for the same models whenever the tests run.
  static int daysAgo(int days) =>
      DateTime.now().subtract(Duration(days: days)).millisecondsSinceEpoch ~/
      1000;

  static final gatewayModels = [
    {
      'id': 'acme/coder-large',
      'name': 'Acme Coder Large',
      'created': daysAgo(30),
      'context_length': 262144,
      'pricing': {'prompt': '0.00000022', 'completion': '0.00000095'},
      'supported_parameters': ['tools', 'temperature'],
      'top_provider': {'max_completion_tokens': 65536},
    },
    {
      'id': 'acme/coder-small',
      'created': daysAgo(90),
      'context_length': 131072,
      'pricing': {'prompt': '0.00000006', 'completion': '0.00000015'},
      'supported_parameters': ['tools'],
    },
    {
      'id': 'acme/chat-notools',
      'supported_parameters': ['temperature'],
    },
    {'id': 'text-embedding-3-small'},
  ];

  Map<String, Object> _editReply(List messages) {
    final last = messages.last as Map;
    final offerEdits =
        last['content'] == 'Prepare both files' ||
        last['tool_call_id'] == 'original-2';
    final revision = last['role'] == 'tool';
    return {
      'choices': [
        {
          'message': {
            'role': 'assistant',
            if (offerEdits)
              'tool_calls': [
                for (final (i, path) in ['first.txt', 'second.txt'].indexed)
                  {
                    'id': '${revision ? 'revised' : 'original'}-${i + 1}',
                    'type': 'function',
                    'function': {
                      'name': 'write_file',
                      'arguments': jsonEncode({
                        'path': path,
                        'content':
                            '${revision ? 'revised' : 'original'} $path\n',
                      }),
                    },
                  },
              ]
            else
              'content': 'Fixture edits complete',
          },
          'finish_reason': offerEdits ? 'tool_calls' : 'stop',
        },
      ],
    };
  }

  Map<String, Object> _projectControlsReply(List messages) {
    final last = messages.last as Map;
    final text = last['content'];
    final (name, args) = switch (text) {
      'list fixture skills' when last['role'] == 'user' => (
        'capability_discover',
        <String, String>{},
      ),
      String text when last['role'] == 'user' && text.startsWith('activate ') =>
        ('skill_activate', {'id': 'skills:${text.substring(9)}'}),
      'write permission fixture' when last['role'] == 'user' => (
        'write_file',
        {'path': 'allowed.txt', 'content': 'synthetic edit'},
      ),
      'run permission fixture' when last['role'] == 'user' => (
        'run_command',
        {
          'executable': 'touch',
          'args': ['command.txt'],
        },
      ),
      _ => ('', <String, String>{}),
    };
    return {
      'choices': [
        {
          'message': {
            'role': 'assistant',
            if (name.isEmpty)
              'content': 'Fixture reply'
            else
              'tool_calls': [
                {
                  'id': 'fixture-${messages.length}',
                  'type': 'function',
                  'function': {'name': name, 'arguments': jsonEncode(args)},
                },
              ],
          },
          'finish_reason': name.isEmpty ? 'stop' : 'tool_calls',
        },
      ],
    };
  }

  void _terminalReply(HttpResponse response, Map body) {
    final messages = body['messages'] as List;
    final last = messages.last as Map;
    final resumedUsage = messages.any(
      (m) => m['role'] == 'user' && m['content'] == 'pause usage',
    );
    final toolResult = last['role'] == 'tool';
    final answer = toolResult ? 'Fixture read complete' : 'Fixture reply';
    final usage = {
      'prompt_tokens': resumedUsage
          ? (toolResult ? 200 : 10000)
          : (toolResult ? 180 : 120),
      'completion_tokens': resumedUsage ? (toolResult ? 15 : 7) : 12,
      'prompt_tokens_details': {'cached_tokens': 0, 'cache_write_tokens': 9},
      'completion_tokens_details': {'reasoning_tokens': 3},
    };
    if (body['stream'] == true) {
      response.headers.contentType = ContentType('text', 'event-stream');
      for (final (delta, reason) in [
        ({'content': 'Fixture '}, null),
        ({'content': 'reply'}, null),
        (<String, String>{}, 'stop'),
      ]) {
        response.write(
          'data: ${jsonEncode({
            'choices': [
              {'delta': delta, 'finish_reason': reason},
            ],
          })}\n\n',
        );
      }
      response.write(
        'data: ${jsonEncode({'choices': [], 'usage': usage})}\n\n',
      );
      response.write('data: [DONE]\n\n');
      return;
    }

    final read =
        last['content'] == 'read fixture' || last['content'] == 'pause usage';
    response.headers.contentType = ContentType.json;
    response.write(
      jsonEncode({
        'model': resumedUsage
            ? (toolResult ? 'backend-B' : 'backend-A')
            : '${body['model']}-resolved',
        'usage': usage,
        'choices': [
          {
            'message': {
              'role': 'assistant',
              if (read)
                'tool_calls': [
                  {
                    'id': 'fixture-read',
                    'type': 'function',
                    'function': {
                      'name': 'read_file',
                      'arguments': '{"path":"fixture.txt"}',
                    },
                  },
                ]
              else
                'content': answer,
            },
            'finish_reason': read ? 'tool_calls' : 'stop',
          },
        ],
      }),
    );
  }

  Future<void> _handle(HttpRequest req) async {
    final body = await utf8.decoder.bind(req).join();
    final segments = req.uri.pathSegments;
    final prefix = segments.isEmpty ? '' : segments.first;
    final rest = segments.skip(1).join('/');
    final record = <String, Object?>{
      'method': req.method,
      'path': req.uri.path,
      'query': req.uri.query,
      'authorization': req.headers.value('authorization'),
      'x-api-key': req.headers.value('x-api-key'),
      'x-goog-api-key': req.headers.value('x-goog-api-key'),
      if (body.isNotEmpty) 'body': jsonDecode(body),
    };
    requests.add(record);
    onRequest?.call(record);
    final res = req.response;
    void json(Object o, [int code = 200]) {
      res.statusCode = code;
      res.headers.contentType = ContentType.json;
      res.write(jsonEncode(o));
    }

    final expected = keys[prefix];
    final presented =
        req.headers.value('x-api-key') ??
        req.headers.value('x-goog-api-key') ??
        req.headers.value('authorization')?.replaceFirst('Bearer ', '');
    final authorized = expected == null || presented == expected;
    try {
      if (req.method == 'POST' &&
          prefix == 'terminal-gemini' &&
          rest.endsWith(':streamGenerateContent')) {
        final model = rest.split('/').last.split(':').first;
        res.headers.contentType = ContentType('text', 'event-stream');
        for (final frame in geminiUsageFrames(model, 'Gemini fixture reply')) {
          res.write('data: ${jsonEncode(frame)}\n\n');
        }
        return;
      }
      if (req.method == 'POST' && rest.endsWith('chat/completions')) {
        if (!authorized) {
          json({
            'error': {'type': 'invalid_api_key'},
          }, 401);
          return;
        }
        if (prefix == 'edits') {
          json(_editReply((record['body'] as Map)['messages'] as List));
          return;
        }
        if (prefix == 'project-controls') {
          json(
            _projectControlsReply((record['body'] as Map)['messages'] as List),
          );
          return;
        }
        if (prefix == 'terminal') {
          _terminalReply(res, record['body'] as Map);
          return;
        }
        final model = (record['body'] as Map)['model'];
        final tools = (record['body'] as Map)['tools'];
        if ('$model'.contains('notools') && tools is List && tools.isNotEmpty) {
          json({
            'error': {'message': 'tools are not supported by this model'},
          }, 400);
          return;
        }
        if ('$model'.contains('typo')) {
          json({
            'error': {'code': 'model_not_found', 'message': 'Unknown model'},
          }, 404);
          return;
        }
        json({
          'choices': [
            {
              'message': {
                'role': 'assistant',
                'content': 'Hello from $model via $prefix',
              },
              'finish_reason': 'stop',
            },
          ],
          'usage': {'prompt_tokens': 3, 'completion_tokens': 5},
        });
        return;
      }
      if (req.method == 'POST' && (prefix, rest) == ('local', 'api/show')) {
        // Ollama's own endpoint, where the context length lives.
        json({
          'model_info': {'qwen3.context_length': 40960},
        });
        return;
      }
      if (req.method != 'GET') {
        json({'error': 'not found'}, 404);
        return;
      }
      if (!authorized && prefix == 'gemini') {
        json({
          'error': {
            'code': 400,
            'status': 'INVALID_ARGUMENT',
            'details': [
              {'reason': 'API_KEY_INVALID'},
            ],
          },
        }, 400);
        return;
      }
      if (!authorized && prefix != 'forbid') {
        json({
          'error': {'type': 'authentication_error'},
        }, 401);
        return;
      }
      switch ((prefix, rest)) {
        case ('echo', 'v1/models'):
          // A careless gateway that repeats the caller's key back.
          json({
            'object': 'list',
            'data': [
              {
                'id': 'acme/echo',
                'name': 'Echo for $presented',
                'supported_parameters': ['tools'],
              },
              {
                'id': 'acme/notools-$presented',
                'supported_parameters': ['temperature'],
              },
              {'id': 'text-embedding-echo', 'name': 'embed $presented'},
            ],
          });
        case ('gw', 'v1/models') || ('plain', 'v1/models'):
          json({'object': 'list', 'data': gatewayModels});
        case ('forbid', _):
          json({'error': 'forbidden'}, 403);
        case ('busy', _):
          json({'error': 'overloaded'}, 503);
        case ('html', _):
          res.headers.contentType = ContentType.html;
          res.write('<html>gateway console</html>');
        case ('redirect', _):
          res.statusCode = 302;
          res.headers.set('location', url('/gw/v1/models'));
        case ('old', 'v1/models'):
          json({
            'object': 'list',
            'data': [
              {'id': 'acme/next', 'created': daysAgo(10)},
              {'id': 'acme/legacy-1', 'created': daysAgo(500)},
              {'id': 'acme/legacy-2', 'created': daysAgo(800)},
            ],
          });
        case ('empty', 'v1/models'):
          json({'object': 'list', 'data': []});
        case ('local', 'v1/models'):
          json({
            'object': 'list',
            'data': [
              {'id': 'qwen3:14b', 'object': 'model', 'owned_by': 'library'},
            ],
          });
        case ('anthropic', 'v1/models'):
          if (req.headers.value('anthropic-version') == null) {
            json({'error': 'version required'}, 400);
            return;
          }
          final second = req.uri.queryParameters['after_id'] == 'claude-a-1';
          json({
            'data': [
              {
                'type': 'model',
                'id': second ? 'claude-b-1' : 'claude-a-1',
                'display_name': second ? 'Claude B' : 'Claude A',
                'created_at': second
                    ? '2025-05-01T00:00:00Z'
                    : '2026-01-01T00:00:00Z',
              },
            ],
            'has_more': !second,
            'first_id': second ? 'claude-b-1' : 'claude-a-1',
            'last_id': second ? 'claude-b-1' : 'claude-a-1',
          });
        case ('gemini', 'models'):
          json({
            'models': [
              {
                'name': 'models/gemini-x',
                'displayName': 'Gemini X',
                'inputTokenLimit': 1048576,
                'outputTokenLimit': 65536,
                'supportedGenerationMethods': [
                  'generateContent',
                  'countTokens',
                ],
              },
              {
                'name': 'models/embedding-001',
                'supportedGenerationMethods': ['embedContent'],
              },
            ],
          });
        default:
          json({'error': 'not found'}, 404);
      }
    } finally {
      await res.close();
    }
  }
}

Future<void> main(List<String> args) async {
  final log = args.isEmpty ? null : File(args.first);
  final fixture = await ModelFixture.start(
    onRequest: (r) =>
        log?.writeAsStringSync('${jsonEncode(r)}\n', mode: FileMode.append),
  );
  stdout.writeln('PORT ${fixture.port}');
  await stdin.drain<void>();
  await fixture.close();
}
