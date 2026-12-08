import 'dart:async';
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
        final created = await cli(['new', '--workspace', work.path]);
        expect(created.exitCode, 0, reason: created.stderr.toString());
        final id = created.stdout.toString().trim();
        final session = Directory('$store/$id');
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
        const timeout = Duration(seconds: 12);
        addTearDown(() async {
          run.kill();
          await run.exitCode.timeout(timeout);
        });
        final stdout = StringBuffer(), stderr = StringBuffer();
        final output = run.stdout.transform(utf8.decoder).forEach(stdout.write);
        final errors = run.stderr.transform(utf8.decoder).forEach(stderr.write);

        Future<T> diagnoseTimeout<T>(Future<T> pending, String phase) async {
          try {
            return await pending;
          } on TimeoutException {
            fail(
              'Sender timed out $phase.\n'
              'Sender stdout:\n$stdout\nSender stderr:\n$stderr',
            );
          }
        }

        final feed = SessionFeed(session);
        Future<Map<String, dynamic>> waitForEvent(String type) =>
            diagnoseTimeout(
              feed
                  .events(follow: true)
                  .where((event) => event['type'] == type)
                  .timeout(timeout)
                  .first,
              'waiting for $type',
            );
        final q = await waitForEvent('questionAsked');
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
        // Verify the sender finished the turn with stdin still open. Then
        // signal EOF so process teardown can finish any pending pipe read.
        await waitForEvent('runFinished');
        await diagnoseTimeout(
          run.stdin.close().timeout(timeout),
          'closing the stdin pipe',
        );
        final code = await diagnoseTimeout(
          run.exitCode.timeout(timeout),
          'waiting for process exit after runFinished and stdin EOF',
        );
        await Future.wait([output, errors]);
        expect(
          code,
          0,
          reason: 'Sender stdout:\n$stdout\nSender stderr:\n$stderr',
        );
        expect(stdout.toString(), contains('Answer: yes'));
        final rows = Session.history(session).toList();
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
