import 'package:harness_cli/src/app/providers.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:harness_cli/harness_cli.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:test/test.dart';
import '../../tool/model_fixture.dart' show geminiUsageFrames;
import '../support/cli_terminal.dart';

void main() {
  test(
    'an authentication error echoing the header cannot disclose credentials',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      const secret = 'sentinel-7f3a9c';
      var requests = 0;
      server.listen((request) async {
        requests++;
        await request.drain<void>();
        request.response.statusCode = 401;
        request.response.write(
          jsonEncode({'error': 'Invalid credential $secret'}),
        );
        await request.response.close();
      });
      final name = providers.keys.first;
      final env = {
        'HARNESS_CONFIG': '${root.path}/config.json',
        'HARNESS_STORE': '${root.path}/store',
        'MY_CREDENTIAL': secret,
      };
      final work = Directory('${root.path}/work')..createSync();
      final t = TestTerminal([
        ('you> ', 'hello'),
        ('you> ', '/config'),
        ('you> ', '/usage'),
        ('you> ', '/exit'),
      ]);
      final h = Harness(HarnessHost(t, Platform.operatingSystem, env, work));
      final setup = Harness(
        HarnessHost(TestTerminal([]), Platform.operatingSystem, env, work),
      );
      expect(
        await setup.run([
          'init',
          '--provider',
          name,
          '--api-key-env',
          'MY_CREDENTIAL',
          '--base-url',
          'http://127.0.0.1:${server.port}',
          '--non-interactive',
        ]),
        0,
      );
      expect(await h.run([]), 0);
      expect(requests, greaterThan(0));
      expect([...t.writes, ...t.errors].join(), isNot(contains(secret)));
      for (final file in root.listSync(recursive: true).whereType<File>()) {
        expect(
          utf8.decode(file.readAsBytesSync(), allowMalformed: true),
          isNot(contains(secret)),
        );
      }
      final rows = Session.history(
        SessionStore(Directory(env['HARNESS_STORE']!)).list().single,
      );
      final request = rows.singleWhere((r) => r['type'] == 'modelRequested');
      final failure = rows.singleWhere(
        (r) => r['type'] == 'modelAttemptFailed',
      );
      expect(failure['usage'], {
        'inputTokens': request['estimate']['total'],
        'outputTokens': 0,
        'source': 'estimated',
        'partial': true,
      });
      expect(
        t.writes.join(),
        contains('Reported totals  not reported by provider'),
      );
      expect(
        rows.lastWhere((r) => r['type'] == 'runFinished')['status'],
        'failed',
      );
    },
  );
  if (providers.containsKey('openai')) {
    for (final streaming in [false, true]) {
      test(
        streaming
            ? 'partial text is marked discarded on retry'
            : 'non-streaming response is shown exactly once',
        () async {
          final root = Directory.systemTemp.createTempSync();
          addTearDown(() => root.deleteSync(recursive: true));
          final work = Directory('${root.path}/work')..createSync();
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => server.close(force: true));
          var requests = 0;
          server.listen((req) async {
            await req.drain<void>();
            requests++;
            if (!streaming) {
              req.response.write(
                jsonEncode({
                  'choices': [
                    {
                      'message': {'role': 'assistant', 'content': 'Hello'},
                      'finish_reason': 'stop',
                    },
                  ],
                }),
              );
            } else {
              req.response.headers.contentType = ContentType(
                'text',
                'event-stream',
              );
              void frame(Object o) =>
                  req.response.write('data: ${jsonEncode(o)}\n\n');
              frame({
                'model': 'fixture-version',
                if (requests == 1)
                  'usage': {
                    'prompt_tokens': 7,
                    'prompt_tokens_details': {'cached_tokens': 0},
                  },
                'choices': [
                  {
                    'delta': {'content': requests == 1 ? 'Hel' : 'Hello'},
                  },
                ],
              });
              if (requests > 1) {
                frame({
                  'choices': [
                    {'delta': {}, 'finish_reason': 'stop'},
                  ],
                });
                frame({
                  'choices': [],
                  'usage': {'prompt_tokens': 13, 'completion_tokens': 4},
                });
                req.response.write('data: [DONE]\n\n');
              }
            }
            await req.response.close();
          });
          final config = File('${root.path}/c.json')
            ..writeAsStringSync(
              jsonEncode({
                'schemaVersion': 2,
                'connections': {
                  'fixture': {
                    'protocol': 'openai',
                    'apiKeyEnv': 'OPENAI_API_KEY',
                    'baseUrl': 'http://127.0.0.1:${server.port}',
                    'stream': streaming,
                  },
                },
                'defaultModel': 'fixture/gpt-4.1',
              }),
            );
          final env = {
            'OPENAI_API_KEY': 'test-only-credential',
            'HARNESS_CONFIG': config.path,
            'HARNESS_STORE': '${root.path}/store',
          };
          final terminal = TestTerminal([
            ('you> ', 'hello'),
            ('you> ', '/exit'),
          ]);
          expect(
            await Harness(
              HarnessHost(terminal, Platform.operatingSystem, env, work),
            ).run([]),
            0,
          );
          expect(requests, streaming ? 2 : 1);
          final output = terminal.writes.join();
          expect('Hello'.allMatches(output), hasLength(1));
          expect('usage:'.allMatches(output), hasLength(1));
          if (streaming)
            expect(
              output,
              contains('Hel\n  (partial response discarded; retrying)'),
            );
          if (streaming) {
            expect(output, contains('20 in / ≥4 out tokens'));
            expect(output, contains('≥0 cached'));
            expect(output, contains('response fixture-version'));
            expect(output, contains('ctx 13/'));
          } else {
            expect(output, contains('not reported by provider'));
            expect(output, contains('estimated'));
          }
          final rows = Session.history(
            SessionStore(Directory(env['HARNESS_STORE']!)).list().single,
          );
          expect(
            rows.lastWhere((r) => r['type'] == 'runFinished')['answer'],
            'Hello',
          );
        },
      );
    }
  }

  test(
    'usage survives cancellation, model switches and reopening',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/work')..createSync();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final release = Completer<void>();
      addTearDown(() async {
        release.complete();
        await server.close(force: true);
      });
      var requests = 0;
      server.listen((req) async {
        requests++;
        await req.drain<void>();
        final response = req.response;
        response.headers.contentType = ContentType('text', 'event-stream');
        void frame(Object data) =>
            response.write('data: ${jsonEncode(data)}\n\n');
        if (req.uri.path == '/v1/messages') {
          response.bufferOutput = false;
          frame({
            'type': 'message_start',
            'message': {
              'model': 'claude-fixture-version',
              'usage': {
                'input_tokens': 30,
                'cache_creation_input_tokens': 20,
                'cache_read_input_tokens': 50,
              },
            },
          });
          frame({
            'type': 'content_block_delta',
            'delta': {'type': 'text_delta', 'text': 'Cancel this answer'},
          });
          await response.flush();
          await release.future;
        } else {
          expect(req.uri.path, endsWith(':streamGenerateContent'));
          for (final data in geminiUsageFrames(
            'gemini-fixture',
            'Second answer',
          )) {
            frame(data);
          }
        }
        await response.close();
      });
      final config = File('${root.path}/config.json')
        ..writeAsStringSync(
          jsonEncode({
            'schemaVersion': 2,
            'defaultModel': 'shortcut',
            'aliases': {
              'shortcut': {'model': 'a/accounting'},
            },
            'models': {
              'a/accounting': {'contextWindow': 16000, 'maxOutputTokens': 256},
              'b/thinking': {'contextWindow': 32000, 'maxOutputTokens': 256},
            },
            'connections': {
              for (final (name, protocol) in [
                ('a', 'anthropic'),
                ('b', 'gemini'),
              ])
                name: {
                  'protocol': protocol,
                  'baseUrl': 'http://127.0.0.1:${server.port}',
                  'noAuth': true,
                  'discovery': 'off',
                  'stream': true,
                },
            },
          }),
        );
      final store = Directory('${root.path}/store');
      Future<String> run(
        List<String> args,
        List<(String, String)> steps, {
        String lang = 'en',
      }) async {
        final terminal = TestTerminal(steps);
        final harness = Harness(
          HarnessHost(terminal, Platform.operatingSystem, {
            'HARNESS_CONFIG': config.path,
            'HARNESS_STORE': store.path,
            'HARNESS_LANG': lang,
          }, work),
        );
        final code = await harness
            .run(args)
            .timeout(
              const Duration(seconds: 20),
              onTimeout: () => throw StateError(
                'Waiting for $steps\n${terminal.writes.join()}',
              ),
            );
        expect(code, 0, reason: terminal.errors.join());
        expect(steps, isEmpty);
        return terminal.writes.join();
      }

      final output = await run([], [
        ('you> ', '/usage'),
        ('you> ', 'start here'),
        ('Cancel this answer', '<interrupt>'),
        ('you> ', '/model b/thinking'),
        ('you> ', 'continue here'),
        ('you> ', '/usage'),
        ('you> ', '/status'),
        ('you> ', '/exit'),
      ]);
      expect(output, contains('No session yet.'));
      expect('usage:'.allMatches(output), hasLength(2));
      expect(
        output,
        contains(
          'a/accounting (response claude-fixture-version) · 100 in / — out',
        ),
      );
      expect(
        output,
        contains(
          'b/thinking (response gemini-fixture-resolved) · 200 in / 15 out',
        ),
      );
      expect(output, contains('ctx 200/32000 (1%)'));
      expect(output, contains('50 cached · 20 cache write'));
      expect(output, contains('Current model  b/thinking'));
      expect(
        output,
        contains(
          'Reported totals  300 in / ≥15 out tokens · 50 cached · ≥20 cache write · ≥5 reasoning',
        ),
      );
      expect(output, contains('tokens: 315'));
      final rows = Session.history(SessionStore(store).list().single);
      final aborted = rows.singleWhere(
        (r) => r['type'] == 'modelAttemptAborted',
      );
      expect(aborted['usage'], containsPair('inputTokens', 100));
      expect(aborted['usage'], isNot(contains('outputTokens')));
      expect(rows.where((r) => r['type'] == 'modelUsageReported'), isNotEmpty);

      final reopened = await run(
        ['--continue'],
        [('you> ', '/usage'), ('you> ', '/exit')],
        lang: 'zh',
      );
      expect(reopened, contains('当前模型  a/accounting'));
      expect(reopened, contains('当前上下文'));
      expect(reopened, contains('估算'));
      expect(reopened, contains('已报告用量  输入 300 / 输出 ≥15 token'));
      expect(reopened, contains('缓存读取 0'));
      expect(requests, 2);
    },
    skip: providers.containsKey('anthropic') && providers.containsKey('gemini')
        ? false
        : 'needs the Anthropic and Gemini adapters',
  );
}
