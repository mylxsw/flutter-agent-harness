import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';

void main() {
  test(
    'rate limits retry without dispatching fragments from a dropped attempt',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/work')..createSync();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var count = 0;
      server.listen((req) async {
        final body = await utf8.decoder.bind(req).join();
        expect(body, isNot(contains('orphan text')));
        count++;
        if (count == 1) {
          req.response.statusCode = 429;
          req.response.headers.set('retry-after', '0');
        } else {
          final delta = count == 2
              ? {
                  'content': 'orphan text',
                  'tool_calls': [
                    {
                      'index': 0,
                      'id': 'c',
                      'function': {
                        'name': 'write_file',
                        'arguments': '{"path":"leak"',
                      },
                    },
                  ],
                }
              : {'content': 'Recovered'};
          req.response.write(
            'data: ${jsonEncode({
              'choices': [
                {'index': 0, 'delta': delta, if (count == 3) 'finish_reason': 'stop'},
              ],
            })}\n\n',
          );
        }
        await req.response.close();
      });
      Future<ProcessResult> cli(List<String> args) => Process.run(
        Platform.resolvedExecutable,
        ['example/harness.dart', ...args, '--store', '${root.path}/store'],
        environment: {
          'OPENAI_API_KEY': 'fixture',
          'OPENAI_BASE_URL': 'http://127.0.0.1:${server.port}',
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
        '--stream',
        'on',
        '--model',
        'live',
        '--provider',
        'openai',
        '--message',
        'report',
      ]);
      expect(run.exitCode, 0, reason: '${run.stderr} ${run.stdout}');
      expect(count, 3);
      final rows = File(
        '${root.path}/store/$id/events.jsonl',
      ).readAsLinesSync().map(jsonDecode);
      expect(
        rows
            .where((e) => e['type'] == 'modelAttemptFailed')
            .map((e) => e['error']['kind']),
        ['rateLimited', 'truncatedStream'],
      );
      expect(rows.where((e) => e['type'] == 'toolProposed'), isEmpty);
      expect(rows.last['answer'], 'Recovered');
    },
  );
  test(
    'repeated native context overflow reduces once and pauses for a larger window',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/work')..createSync();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var count = 0;
      server.listen((req) async {
        final body = await utf8.decoder.bind(req).join();
        expect(body, isNot(contains('orphan text')));
        count++;
        req.response.statusCode = 413;
        await req.response.close();
      });
      Future<ProcessResult> cli(List<String> args) => Process.run(
        Platform.resolvedExecutable,
        ['example/harness.dart', ...args, '--store', '${root.path}/store'],
        environment: {
          'OPENAI_API_KEY': 'fixture',
          'OPENAI_BASE_URL': 'http://127.0.0.1:${server.port}',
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
        '--stream',
        'on',
        '--model',
        'live',
        '--provider',
        'openai',
        '--message',
        'report',
      ]);
      expect(run.exitCode, 7, reason: '${run.stderr} ${run.stdout}');
      expect(count, 2);
      final rows = File(
        '${root.path}/store/$id/events.jsonl',
      ).readAsLinesSync().map(jsonDecode);
      expect(rows.last['reason'], 'contextOverflow');
      final requests = rows
          .where((e) => e['type'] == 'modelRequested')
          .toList();
      expect(
        requests.last['estimate']['calibration'],
        greaterThan(requests.first['estimate']['calibration']),
      );
    },
  );
}
