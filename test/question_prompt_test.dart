import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/session.dart';
import 'package:test/test.dart';

Future<Map<String, dynamic>> _waitForEvent(
  SessionFeed feed,
  String type, {
  required Duration timeout,
  required String Function() senderOutput,
}) async {
  const pollInterval = Duration(milliseconds: 50);
  final clock = Stopwatch()..start();
  while (true) {
    await for (final event in feed.events()) {
      if (event['type'] == type) return event;
    }
    final remaining = timeout - clock.elapsed;
    if (remaining <= Duration.zero) {
      throw TimeoutException(
        'Sender timed out waiting for $type.\n${senderOutput()}',
        timeout,
      );
    }
    await Future<void>.delayed(
      remaining < pollInterval ? remaining : pollInterval,
    );
  }
}

void main() {
  test(
    'a quiet journal reports the event timeout without another write',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final workspace = Directory('${root.path}/work')..createSync();
      final session = SessionStore(
        Directory('${root.path}/store'),
      ).create(workspace);

      await expectLater(
        _waitForEvent(
          SessionFeed(session),
          'runFinished',
          timeout: const Duration(milliseconds: 150),
          senderOutput: () => 'captured sender output',
        ).timeout(
          const Duration(seconds: 2),
          onTimeout: () => fail('A quiet journal kept the event waiter alive.'),
        ),
        throwsA(
          isA<TimeoutException>().having(
            (error) => error.message,
            'message',
            'Sender timed out waiting for runFinished.\ncaptured sender output',
          ),
        ),
      );
    },
  );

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

        String senderOutput() =>
            'Sender stdout:\n$stdout\nSender stderr:\n$stderr';

        Future<T> diagnoseTimeout<T>(Future<T> pending, String phase) async {
          try {
            return await pending;
          } on TimeoutException {
            fail('Sender timed out $phase.\n${senderOutput()}');
          }
        }

        final feed = SessionFeed(session);
        Future<Map<String, dynamic>> waitForEvent(String type) => _waitForEvent(
          feed,
          type,
          timeout: timeout,
          senderOutput: senderOutput,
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
        expect(code, 0, reason: senderOutput());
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
