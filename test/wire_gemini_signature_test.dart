import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';

void main() {
  test(
    'a missing signature retries a prior tool exchange as text exactly once',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/work')..createSync();
      File('${work.path}/note.txt').writeAsStringSync('remember me');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final requests = <String>[];
      server.listen((req) async {
        requests.add(await utf8.decoder.bind(req).join());
        if (requests.length == 2) {
          req.response.statusCode = 400;
          req.response.write(
            jsonEncode({
              'error': {
                'code': 400,
                'status': 'INVALID_ARGUMENT',
                'message': 'Function call is missing a thought_signature.',
              },
            }),
          );
        } else {
          final part = requests.length == 1
              ? {
                  'functionCall': {
                    'name': 'read_file',
                    'args': {'path': 'note.txt'},
                  },
                }
              : {'text': 'Recovered'};
          final frame = {
            'candidates': [
              {
                'content': {
                  'parts': [part],
                },
                'finishReason': 'STOP',
              },
            ],
          };
          req.response.write('data: ${jsonEncode(frame)}\n\n');
        }
        await req.response.close();
      });
      Future<ProcessResult> cli(List<String> args) => Process.run(
        Platform.resolvedExecutable,
        ['example/harness.dart', ...args, '--store', '${root.path}/store'],
        environment: {
          'GEMINI_API_KEY': 'fixture',
          'GEMINI_BASE_URL': 'http://127.0.0.1:${server.port}',
        },
      );
      final id = (await cli([
        'new',
        '--workspace',
        work.path,
      ])).stdout.toString().trim();
      final run = await cli([
        'send',
        '--id',
        id,
        '--model',
        'live',
        '--provider',
        'gemini',
        '--message',
        'read note',
      ]);
      expect(run.exitCode, 0, reason: '${run.stdout} ${run.stderr}');
      expect(requests, hasLength(3));
      expect(requests.last, isNot(contains('"functionResponse":')));
      expect(requests.last, contains('remember me'));
      final rows = File(
        '${root.path}/store/$id/events.jsonl',
      ).readAsLinesSync().map(jsonDecode);
      expect(rows.where((e) => e['type'] == 'toolStarted'), hasLength(1));
      expect(
        rows
            .where((e) => e['type'] == 'modelRequested')
            .last['continuations']['flattened'],
        true,
      );
    },
  );
}
