import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/session.dart';
import 'package:test/test.dart';

void main() {
  test(
    'a second client steers the running task and queues the next question',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/work')..createSync();
      File('${work.path}/note.txt').writeAsStringSync('note');
      final store = '${root.path}/store';
      Future<ProcessResult> cli(List<String> args) => Process.run(
        Platform.resolvedExecutable,
        ['example/harness.dart', ...args, '--store', store],
      );
      final id = (await cli([
        'new',
        '--workspace',
        work.path,
      ])).stdout.toString().trim();
      final dir = Directory('$store/$id');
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
          'scripted-stream',
          '--message',
          'work 6 on note.txt',
        ],
        environment: {'HARNESS_TEST_HOLD_BEFORE': 'execution'},
      );
      addTearDown(() => run.kill());
      await run.stdin.close();
      final output = run.stdout.transform(utf8.decoder).join();
      final errors = run.stderr.transform(utf8.decoder).join();
      final started = await SessionFeed(dir)
          .events(follow: true)
          .firstWhere((e) => e['type'] == 'modelRequested')
          .timeout(const Duration(seconds: 45));
      final steer = await cli([
        'send',
        '--id',
        id,
        '--steer',
        '--message',
        'focus on line 1',
      ]);
      expect(steer.exitCode, 0, reason: steer.stderr.toString());
      final queue = await cli([
        'send',
        '--id',
        id,
        '--queue',
        '--request-id',
        'next',
        '--message',
        'ask Proceed? options yes|no',
      ]);
      expect(queue.exitCode, 0, reason: queue.stderr.toString());
      final controls = Directory('${dir.path}/control');
      final release = Timer.periodic(const Duration(milliseconds: 30), (_) {
        for (final f in controls.listSync().whereType<File>()) {
          if (f.uri.pathSegments.last.startsWith('held-')) f.deleteSync();
        }
      });
      addTearDown(release.cancel);
      expect(
        await run.exitCode.timeout(const Duration(seconds: 30)),
        8,
        reason: await errors,
      );
      expect(
        await output,
        contains('Worked 6 steps; steered: focus on line 1'),
      );
      final rows = Session.history(dir).toList();
      expect(
        rows.singleWhere(
          (r) => r['type'] == 'inputApplied' && r['kind'] == 'steer',
        )['runId'],
        started['runId'],
      );
      expect(
        rows.where(
          (r) => r['type'] == 'runStarted' && r['requestId'] == 'next',
        ),
        hasLength(1),
      );
    },
  );
}
