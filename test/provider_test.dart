import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/openai.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:test/test.dart';
import 'support/live_provider.dart';

void main() {
  test(
    'choice zero dispatches its grouped effects sequentially across denial',
    () async {
      final trace = <String>[];
      final requests = <Json>[];
      final ids = ['keep', 'skip', 'last'];
      final adapter = OpenAiModel('fixture', (body) async {
        requests.add(body);
        if (requests.length == 1)
          return {
            'choices': [
              {
                'index': 1,
                'finish_reason': 'stop',
                'message': {'content': 'Wrong choice'},
              },
              {
                'index': 0,
                'finish_reason': 'tool_calls',
                'message': {
                  'tool_calls': [
                    for (final id in ids)
                      {
                        'id': id,
                        'type': 'function',
                        'function': {
                          'name': 'edit',
                          'arguments': jsonEncode({'item': id}),
                        },
                      },
                  ],
                },
              },
            ],
          };
        return {
          'choices': [
            {
              'index': 0,
              'finish_reason': 'stop',
              'message': {'content': 'Done'},
            },
          ],
        };
      });
      final log = MemoryLog();
      final run = Run(
        model: adapter.call,
        log: log,
        tools: {
          'edit': Tool((args) {
            trace.add('apply ${args['item']}');
            return {'status': 'ok'};
          }, diff: (args) => args['item']),
        },
        approve: (event) async {
          final item = event['diff'];
          trace.add('approve $item');
          return item != 'skip';
        },
      );
      expect(
        await run.execute('Edit three items'),
        'completed',
        reason: log.events.last.toString(),
      );
      expect(trace, [
        'approve keep',
        'apply keep',
        'approve skip',
        'approve last',
        'apply last',
      ]);
      expect(requests.length, 2);
      final messages = requests.last['messages'] as List;
      expect(messages.map((m) => m['role']), [
        'user',
        'assistant',
        'tool',
        'tool',
        'tool',
      ]);
      final calls = messages[1]['tool_calls'] as List;
      expect(calls.map((c) => c['id']), ids);
      expect(
        calls.map((c) => jsonDecode(c['function']['arguments'])['item']),
        ids,
      );
      expect(messages.skip(2).map((m) => m['tool_call_id']), ids);
      expect(messages.skip(2).map((m) => jsonDecode(m['content'])['status']), [
        'ok',
        'denied',
        'ok',
      ]);
      expect(
        log.events
            .where((e) => e['type'] == 'toolFinished')
            .map((e) => e['toolCallId'])
            .toSet()
            .length,
        3,
      );
    },
  );
  for (final suffix in ['', '/']) {
    test('HTTP adapter preserves base prefix with suffix "$suffix"', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final adapter = OpenAiModel.environment({
        'OPENAI_BASE_URL': 'http://127.0.0.1:${server.port}/gateway/v1$suffix',
        'OPENAI_API_KEY': 'dummy',
        'OPENAI_MODEL': 'fixture',
      });
      final exchange = server.first.then((req) async {
        expect(req.method, 'POST');
        expect(req.uri.path, '/gateway/v1/chat/completions');
        expect(req.headers.value('Authorization'), 'Bearer dummy');
        expect(
          jsonDecode(await utf8.decoder.bind(req).join())['model'],
          'fixture',
        );
        req.response.write(
          jsonEncode({
            'choices': [
              {
                'finish_reason': 'stop',
                'message': {'content': 'Wired'},
              },
            ],
          }),
        );
        await req.response.close();
      });
      expect((await adapter.call([], {})).text, 'Wired');
      await exchange;
    });
  }
  test('303 redirect receives no follow-up request or credentials', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final paths = <String>[];
    server.listen((req) async {
      paths.add(req.uri.path);
      if (req.uri.path != '/next') {
        req.response.statusCode = 303;
        req.response.headers.set('Location', '/next');
      }
      await req.response.close();
    });
    final adapter = OpenAiModel.environment({
      'OPENAI_BASE_URL': 'http://127.0.0.1:${server.port}',
      'OPENAI_API_KEY': 'dummy',
    });
    await expectLater(
      adapter.call([], {}),
      throwsA(
        isA<HttpException>().having(
          (e) => e.message,
          'status',
          contains('303'),
        ),
      ),
    );
    expect(paths, ['/chat/completions']);
  });

  test(
    'adapter preserves provider call identity and sends actual results',
    () async {
      var turns = 0;
      final model = OpenAiModel('test', (body) async {
        expect(body['tools'].single['function']['name'], 'read_file');
        if (turns++ == 0)
          return {
            'choices': [
              {
                'finish_reason': 'tool_calls',
                'message': {
                  'tool_calls': [
                    {
                      'id': 'provider-call',
                      'function': {'name': 'read_file', 'arguments': '{}'},
                    },
                  ],
                },
              },
            ],
          };
        expect(body['messages'].last['tool_call_id'], 'provider-call');
        expect(body['messages'].last['content'], contains('read content'));
        return {
          'choices': [
            {
              'finish_reason': 'stop',
              'message': {'content': 'Done'},
            },
          ],
        };
      });
      expect(
        await Run(
          model: model.call,
          log: MemoryLog(),
          tools: {
            'read_file': Tool((_) => {'text': 'read content'}),
          },
        ).execute('Read'),
        'completed',
      );
    },
  );
  test(
    'live CLI edits the sample through approved tools',
    () async {
      final dir = Directory.systemTemp.createTempSync();
      addTearDown(() => dir.deleteSync(recursive: true));
      final paths = [
        '--workspace',
        '${dir.path}/work',
        '--session',
        '${dir.path}/session',
      ];
      Future<ProcessResult> cli(List<String> args) => Process.run(
        Platform.resolvedExecutable,
        ['example/demo.dart', ...args],
      );
      expect((await cli(['init', ...paths])).exitCode, 0);
      final run = await cli([
        'run',
        ...paths,
        '--model',
        'live',
        '--provider',
        'openai',
        '--decision',
        'approve',
      ]);
      final summary = liveFailureSummary(
        File('${dir.path}/session/events.jsonl'),
      );
      expect(run.exitCode, 0, reason: summary);
      expect(
        byteMismatch(
          utf8.encode('Status: ready\n'),
          File('${dir.path}/work/note.txt').readAsBytesSync(),
        ),
        isNull,
        reason: summary,
      );
    },
    tags: 'live',
    timeout: const Timeout(Duration(minutes: 10)),
    skip: Platform.environment.containsKey('OPENAI_API_KEY')
        ? false
        : 'OPENAI_API_KEY is absent',
  );
}
