import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:test/test.dart';
import 'package:crypto/crypto.dart';
import 'edit_evidence.dart';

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
          final header = switch (prefix) {
            'ANTHROPIC' => 'x-api-key',
            'GEMINI' => 'x-goog-api-key',
            _ => 'authorization',
          };
          expect(
            req.headers.value(header),
            prefix == 'OPENAI' ? 'Bearer $key' : key,
          );
          if (step == 5) {
            expect(body, contains('I will search.'));
            expect(body, contains('Changed note.txt from draft to ready.'));
          }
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
            null,
          ][step];
          final arguments = switch (step) {
            1 => {'query': 'draft', 'path': '', 'cursor': ''},
            2 => {'path': 'note.txt'},
            3 => {
              'path': 'note.txt',
              'oldText': 'draft',
              'newText': 'ready',
              if (endpoint == '/chat/completions') ...{
                'content': '',
                'replaceAll': false,
              },
              'expectedVersion': version,
            },
            _ => <String, dynamic>{},
          };
          final text = step == 1
              ? 'I will search.'
              : step == 4
              ? 'Changed note.txt from draft to ready.'
              : step == 5
              ? 'Reported ready.'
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
      if (prefix == 'OPENAI') {
        final functions = (jsonDecode(bodies.first)['tools'] as List).map(
          (t) => t['function'] ?? t,
        );
        final edit = functions.singleWhere((f) => f['name'] == 'edit_file');
        if (endpoint == '/chat/completions') expect(edit['strict'], false);
        expect(
          edit['parameters']['properties']['newText']['description'],
          contains('only the matched substring'),
        );
        expect(edit['description'], contains('omit content'));
        expect(
          edit['parameters']['required'],
          unorderedEquals(['expectedVersion', 'path', 'oldText', 'newText']),
        );
        expect(edit['parameters']['properties'], isNot(contains('content')));
      }
      expect(bodies.last, contains('I will search.'));
      final rows = Session.history(Directory('$store/$id')).toList();
      expect(rows.where((e) => e['type'] == 'modelResponded'), hasLength(4));
      expect(
        rows.where((e) => e['type'] == 'modelOutputDelta'),
        streaming ? isNotEmpty : isEmpty,
      );
      expect(rows.last['answer'], 'Changed note.txt from draft to ready.');
      expect(jsonEncode(rows), isNot(contains(key)));
      final cfg = rows.singleWhere((e) => e['type'] == 'configSnapshot');
      expect(cfg['model']['provider'], provider);
      expect(cfg['model']['endpointOrigin'], 'http://127.0.0.1:${server.port}');
      final projection = [
        for (final r in rows)
          if (r['type'] == 'modelResponded')
            {
              'kind': r['kind'],
              'stopReason': r['stopReason'],
              'content': r['content'],
              'tools': [for (final c in r['calls']) c['name']],
            }
          else if (r['type'] == 'toolFinished')
            {'name': r['name'], 'status': r['result']['status'] ?? 'ok'}
          else if (r['type'] == 'runFinished')
            {'status': r['status'], 'answer': r['answer']},
      ];
      expect(
        projection,
        jsonDecode(
          File(
            'test/fixtures/phase4/read_edit_projection.json',
          ).readAsStringSync(),
        ),
      );
      final report = await cli([
        'send',
        '--id',
        id,
        '--model',
        'live',
        '--provider',
        provider,
        '--stream',
        streaming ? 'on' : 'off',
        '--message',
        editEvidencePrompt,
      ]);
      expect(report.exitCode, 0, reason: '${report.stdout} ${report.stderr}');
      if (endpoint == '/chat/completions') {
        final messages = jsonDecode(bodies.last)['messages'] as List;
        final editCall = messages
            .expand((m) => (m['tool_calls'] as List?) ?? const [])
            .singleWhere((c) => c['function']['name'] == 'edit_file');
        expect(
          jsonDecode(editCall['function']['arguments'])['path'],
          'note.txt',
        );
        final receipt = messages.singleWhere(
          (m) => m['role'] == 'tool' && m['tool_call_id'] == editCall['id'],
        );
        final result = jsonDecode(receipt['content']);
        expect(result['status'], 'ok');
        expect(
          result['version'],
          sha256.convert(note.readAsBytesSync()).toString(),
        );
        final prompt = messages.last['content'] as String;
        for (final field in [
          'arguments.path',
          'result.status',
          'result.version',
        ]) {
          expect(prompt, contains(field));
        }
        expect(prompt, isNot(matches(RegExp(r'\bok\b', caseSensitive: false))));
        expect(prompt, isNot(contains(result['version'])));
      }
      final events = await cli(['events', '--id', id]);
      expect(events.stdout, File('$store/$id/events.jsonl').readAsStringSync());
    },
    // Four Dart CLI processes start in sequence and exchange five HTTP requests.
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
