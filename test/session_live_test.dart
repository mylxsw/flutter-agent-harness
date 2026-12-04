import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';

void main() {
  test(
    'live custom follow-up receives actual evidence and prior assistant answer',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/src')..createSync();
      File('${work.path}/color').writeAsStringSync('turquoise');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final bodies = <Map>[];
      server.listen((request) async {
        bodies.add(jsonDecode(await utf8.decoder.bind(request).join()) as Map);
        final first = bodies.length == 1;
        request.response.write(
          jsonEncode({
            'choices': [
              {
                'index': 0,
                'finish_reason': first ? 'tool_calls' : 'stop',
                'message': first
                    ? {
                        'tool_calls': [
                          {
                            'id': 'call1',
                            'function': {
                              'name': 'read_file',
                              'arguments': '{"path":"color"}',
                            },
                          },
                        ],
                      }
                    : {'content': 'Found turquoise'},
              },
            ],
          }),
        );
        await request.response.close();
      });
      Future<List<dynamic>> cli(List<String> args) async {
        final result = await Process.run(
          Platform.resolvedExecutable,
          ['example/harness.dart', ...args, '--store', '${root.path}/store'],
          environment: {
            'OPENAI_API_KEY': 'loopback-fixture',
            'OPENAI_BASE_URL': 'http://127.0.0.1:${server.port}/v1',
          },
        );
        expect(result.exitCode, 0, reason: result.stderr.toString());
        if (args.first == 'new')
          return [
            {'sessionId': result.stdout.toString().trim()},
          ];
        if (args.first == 'send') return [];
        return const LineSplitter()
            .convert(result.stdout as String)
            .map(jsonDecode)
            .toList();
      }

      final id =
          (await cli(['new', '--workspace', work.path])).single['sessionId']
              as String;
      for (final (key, task) in [
        ('r1', 'Inspect my color'),
        ('r2', 'What did the tool actually find?'),
      ]) {
        await cli([
          'send',
          '--id',
          id,
          '--model',
          'live',
          '--provider',
          'openai',
          '--request-id',
          key,
          '--message',
          task,
        ]);
      }
      final messages = bodies.last['messages'] as List;
      expect(messages.last['content'], 'What did the tool actually find?');
      expect(
        messages.where(
          (m) => m['role'] == 'assistant' && m['content'] == 'Found turquoise',
        ),
        hasLength(1),
      );
      expect(
        messages.where(
          (m) =>
              m['role'] == 'tool' &&
              jsonDecode(m['content'])['content'] == 'turquoise',
        ),
        hasLength(1),
      );
    },
  );
}
