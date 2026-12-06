import 'dart:convert';
import 'dart:io';
import 'package:harness_cli/harness_cli.dart';
import 'package:harness_cli/src/app/providers.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:test/test.dart';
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
                req.response.write('data: [DONE]\n\n');
              }
            }
            await req.response.close();
          });
          final profile = {
            ...defaults('openai'),
            'apiKeyEnv': 'OPENAI_API_KEY',
            'baseUrl': 'http://127.0.0.1:${server.port}',
            'stream': streaming,
          };
          final config = File('${root.path}/c.json')
            ..writeAsStringSync(
              jsonEncode({
                'schemaVersion': 1,
                'profiles': {'test': profile},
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
          if (streaming)
            expect(
              output,
              contains('Hel\n  (partial response discarded; retrying)'),
            );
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
}
