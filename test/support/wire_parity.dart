import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:test/test.dart';

typedef FixtureEncoder =
    List<Json> Function(String text, String? name, Json arguments, int step);

void runReadEditParity(
  String provider,
  String prefix,
  String endpoint,
  FixtureEncoder encode, {
  bool streaming = true,
}) {
  test(
    '$provider (streaming $streaming) edits from observed bytes and retains the tool exchanges',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/work')..createSync();
      final note = File('${work.path}/note.txt')
        ..writeAsStringSync('Status: draft\n');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final bodies = <String>[];
      const key = 'sk-fixture-secret-4f2a';
      server.listen((req) async {
        final body = await utf8.decoder.bind(req).join();
        bodies.add(body);
        final step = bodies.length;
        try {
          expect(req.uri.path, endsWith(endpoint));
          expect(req.uri.toString() + body, isNot(contains(key)));
          final version = RegExp(
            '[a-f0-9]{64}',
          ).allMatches(body).lastOrNull?.group(0);
          final name = [
            null,
            'search_text',
            'read_file',
            'edit_file',
            null,
          ][step];
          final arguments = switch (step) {
            1 => {'query': 'draft'},
            2 => {'path': 'note.txt'},
            3 => {
              'path': 'note.txt',
              'oldText': 'draft',
              'newText': 'ready',
              'expectedVersion': version,
            },
            _ => <String, dynamic>{},
          };
          final text = step == 1
              ? 'I will search.'
              : step == 4
              ? 'Changed note.txt from draft to ready.'
              : '';
          req.response.headers.contentType = ContentType(
            'text',
            'event-stream',
          );
          if (!streaming) {
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode(encode(text, name, arguments, step).single),
            );
          } else
            for (final frame in encode(text, name, arguments, step)) {
              req.response.write('data: ${jsonEncode(frame)}\n\n');
            }
        } finally {
          await req.response.close();
        }
      });
      final store = '${root.path}/store';
      Future<ProcessResult> cli(List<String> args) => Process.run(
        Platform.resolvedExecutable,
        ['example/harness.dart', ...args, '--store', store],
        environment: {
          '${prefix}_API_KEY': key,
          '${prefix}_BASE_URL': 'http://127.0.0.1:${server.port}/v1',
        },
      );
      final id = (await cli([
        'new',
        '--workspace',
        work.path,
      ])).stdout.toString().trim();
      final send = await cli([
        'send',
        '--id',
        id,
        '--model',
        'live',
        '--provider',
        provider,
        '--stream',
        streaming ? 'on' : 'off',
        '--decision',
        'approve',
        '--message',
        'replace draft with ready',
      ]);
      expect(send.exitCode, 0, reason: '${send.stdout} ${send.stderr}');
      expect(note.readAsStringSync(), 'Status: ready\n');
      expect(bodies, hasLength(4));
      expect(bodies.last, contains('I will search.'));
      final rows = Session.history(Directory('$store/$id')).toList();
      expect(rows.where((e) => e['type'] == 'modelResponded'), hasLength(4));
      expect(
        rows.where((e) => e['type'] == 'modelOutputDelta'),
        streaming ? isNotEmpty : isEmpty,
      );
      expect(rows.last['answer'], 'Changed note.txt from draft to ready.');
      expect(jsonEncode(rows), isNot(contains(key)));
    },
  );
}
