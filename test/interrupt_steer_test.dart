import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/session.dart';
import 'package:test/test.dart';

void main() {
  test(
    'an interrupt aborts the active request before its tool can be proposed',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/work')..createSync();
      File('${work.path}/note.txt').writeAsStringSync('draft');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final bodies = <String>[];
      server.listen((req) async {
        final body = await utf8.decoder.bind(req).join();
        bodies.add(body);
        if (bodies.length == 1) {
          req.response.bufferOutput = false;
          req.response.write(
            'data: {"choices":[{"index":0,"delta":{"content":"orphan"}}]}\n\n',
          );
          await req.response.flush();
        } else {
          req.response.write(
            'data: {"choices":[{"index":0,"delta":{"content":"Adjusted"},"finish_reason":"stop"}]}\n\n',
          );
          await req.response.close();
        }
      });
      final store = '${root.path}/store';
      Future<ProcessResult> cli(List<String> args) => Process.run(
        Platform.resolvedExecutable,
        ['example/harness.dart', ...args, '--store', store],
      );
      final id = (await cli([
            'new',
            '--workspace',
            work.path,
          ])).stdout.toString().trim(),
          dir = Directory('$store/$id');
      final run = await Process.start(
        Platform.resolvedExecutable,
        [
          'example/harness.dart',
          'send',
          '--store',
          store,
          '--id',
          id,
          '--model',
          'live',
          '--provider',
          'openai',
          '--stream',
          'on',
          '--message',
          'read note',
        ],
        environment: {
          'OPENAI_API_KEY': 'fixture',
          'OPENAI_BASE_URL': 'http://127.0.0.1:${server.port}',
        },
      );
      addTearDown(() => run.kill());
      final out = run.stdout.drain<void>(), err = run.stderr.drain<void>();
      await SessionFeed(dir)
          .events(follow: true)
          .firstWhere((e) => e['type'] == 'modelOutputDelta')
          .timeout(const Duration(seconds: 45));
      final steer = await cli([
        'send',
        '--id',
        id,
        '--steer',
        '--interrupt',
        '--message',
        'answer briefly',
      ]);
      expect(steer.exitCode, 0, reason: steer.stderr.toString());
      expect(await run.exitCode.timeout(const Duration(seconds: 20)), 0);
      await Future.wait([out, err]);
      expect(bodies.last, contains('answer briefly'));
      expect(bodies.last, isNot(contains('orphan')));
      expect(
        Session.history(
          dir,
        ).singleWhere((e) => e['type'] == 'modelAttemptAborted')['reason'],
        'superseded',
      );
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
