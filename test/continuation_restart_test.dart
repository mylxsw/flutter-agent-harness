import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';

void main() {
  test(
    'Responses restores opaque reasoning after reopening without exposing it in events',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/work')..createSync();
      File('${work.path}/note.txt').writeAsStringSync('draft');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final bodies = <String>[];
      server.listen((req) async {
        bodies.add(await utf8.decoder.bind(req).join());
        final first = bodies.length == 1;
        for (final frame in [
          if (first) ...[
            {
              'type': 'response.output_item.done',
              'item': {
                'type': 'reasoning',
                'id': 'r1',
                'encrypted_content': 'opaque-secret',
                'summary': [],
              },
            },
            {
              'type': 'response.output_item.added',
              'output_index': 1,
              'item': {
                'type': 'function_call',
                'name': 'read_file',
                'call_id': 'call1',
              },
            },
            {
              'type': 'response.function_call_arguments.delta',
              'output_index': 1,
              'delta': '{"path":"note.txt"}',
            },
            {
              'type': 'response.function_call_arguments.done',
              'output_index': 1,
              'arguments': '{"path":"note.txt"}',
            },
          ] else
            {'type': 'response.output_text.delta', 'delta': 'Read the note'},
          {
            'type': 'response.completed',
            'response': {
              'usage': {'input_tokens': 100, 'output_tokens': 10},
            },
          },
        ])
          req.response.write('data: ${jsonEncode(frame)}\n\n');
        await req.response.close();
      });
      Future<ProcessResult> cli(List<String> args) => Process.run(
        Platform.resolvedExecutable,
        ['example/harness.dart', ...args, '--store', '${root.path}/store'],
        environment: {
          'OPENAI_BASE_URL': 'http://127.0.0.1:${server.port}',
          'OPENAI_API_KEY': 'fixture',
        },
      );
      final id = (await cli([
        'new',
        '--workspace',
        work.path,
      ])).stdout.toString().trim();
      for (final task in ['read note.txt', 'report']) {
        final run = await cli([
          'send',
          '--id',
          id,
          '--model',
          'live',
          '--provider',
          'openai-responses',
          '--message',
          task,
        ]);
        expect(run.exitCode, 0, reason: run.stderr.toString());
      }
      expect(bodies.last, contains('opaque-secret'));
      expect(
        File('${root.path}/store/$id/events.jsonl').readAsStringSync(),
        isNot(contains('opaque-secret')),
      );
    },
  );
}
