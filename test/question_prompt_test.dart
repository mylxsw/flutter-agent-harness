import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/session.dart';
import 'package:test/test.dart';

void main() {
  for (final remote in [false, true]) {
    test(
      remote
          ? 'a second client answers the open question'
          : 'numbered prompt answers are applied before the next model request',
      () async {
        final root = Directory.systemTemp.createTempSync();
        addTearDown(() => root.deleteSync(recursive: true));
        final work = Directory('${root.path}/work')..createSync();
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
        final run = await Process.start(Platform.resolvedExecutable, [
          'example/harness.dart',
          'send',
          '--store',
          store,
          '--id',
          id,
          '--model',
          'scripted-stream',
          '--message',
          'ask Proceed? options yes|no',
        ]);
        addTearDown(() => run.kill());
        final output = run.stdout.transform(utf8.decoder).join(),
            errors = run.stderr.transform(utf8.decoder).join();
        final q = await SessionFeed(Directory('$store/$id'))
            .events(follow: true)
            .firstWhere((r) => r['type'] == 'questionAsked')
            .timeout(const Duration(seconds: 12));
        if (remote) {
          final answer = await cli([
            'answer',
            '--id',
            id,
            '--question',
            q['questionId'],
            '--choice',
            'yes',
          ]);
          expect(answer.exitCode, 0, reason: answer.stderr.toString());
        } else {
          run.stdin.writeln('1');
          await run.stdin.flush();
        }
        final code = await run.exitCode.timeout(const Duration(seconds: 12));
        final stdout = await output, stderr = await errors;
        expect(
          code,
          0,
          reason: 'Sender stdout:\n$stdout\nSender stderr:\n$stderr',
        );
        expect(stdout, contains('Answer: yes'));
        final rows = Session.history(Directory('$store/$id')).toList();
        expect(rows.where((r) => r['type'] == 'runPaused'), isEmpty);
        expect(
          rows.where((r) => r['type'] == 'questionAnswered'),
          hasLength(1),
        );
        expect(
          rows.singleWhere((r) => r['type'] == 'runFinished')['status'],
          'completed',
        );
        if (remote) {
          expect(
            Directory('$store/$id/control').listSync().where(
              (entry) => entry.uri.pathSegments.last.startsWith('answer-'),
            ),
            isEmpty,
          );
        }
      },
    );
  }
}
