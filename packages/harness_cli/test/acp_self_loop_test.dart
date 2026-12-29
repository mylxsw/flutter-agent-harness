@TestOn('mac-os || linux')
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_agent_harness/adapters/acp.dart';
import 'package:flutter_agent_harness/external_agent.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:test/test.dart';

Future<T> _until<T>(FutureOr<T?> Function() check) async {
  final elapsed = Stopwatch()..start();
  while (elapsed.elapsed < const Duration(seconds: 15)) {
    final value = await check();
    if (value != null) return value;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  throw TimeoutException('The ACP adapter did not reach the expected state.');
}

void main() {
  test(
    'AcpAgentAdapter spawns Harness, streams, approves and cancels',
    () async {
      final root = Directory.systemTemp.createTempSync('harness-acp-self-loop');
      addTearDown(() => root.deleteSync(recursive: true));
      final workspace = Directory('${root.path}/workspace')..createSync();
      final store = Directory('${root.path}/store');
      // Each dispatch starts a fresh CLI. Compile its Dart sources only once.
      final kernel = File('${root.path}/harness.dill').absolute;
      final build = await Process.run(Platform.resolvedExecutable, [
        'compile',
        'kernel',
        'bin/harness.dart',
        '-o',
        kernel.path,
      ]);
      expect(build.exitCode, 0, reason: '${build.stdout}\n${build.stderr}');
      final adapter = AcpAgentAdapter(
        directory: Directory('${root.path}/adapter'),
        executable: Platform.resolvedExecutable,
        arguments: [
          kernel.path,
          'acp',
          '--model',
          'scripted:test',
          '--no-sandbox',
          '--config',
          '${root.path}/config.json',
          '--store',
          store.path,
        ],
      );

      Future<ExternalReceipt> dispatch(String key, String prompt) =>
          adapter.dispatch(
            ExternalDispatch(
              key: key,
              workspace: workspace.path,
              prompt: prompt,
            ),
          );

      Future<ExternalObservation> wait(
        ExternalReceipt receipt,
        TaskState state,
      ) => _until(() async {
        final row = await adapter.poll(receipt);
        if (row.state == state) return row;
        if (row.state.terminal)
          throw StateError('Unexpected ACP result: ${row.toJson()}');
        return null;
      });

      final stream = await dispatch('stream', 'stream 20 slow');
      await _until(() async {
        final row = await adapter.poll(stream);
        return row.state == TaskState.running && row.data['answer'] is String
            ? row
            : null;
      });
      final streamed = await wait(stream, TaskState.succeeded);
      expect(
        streamed.data['answer'],
        List.generate(20, (i) => 'chunk ${i + 1}').join(' '),
      );

      final edit = await dispatch('edit', 'write allowed.txt approved');
      final waiting = await wait(edit, TaskState.waitingApproval);
      final request = waiting.data['approvals'].single;
      expect(request['toolCall']['name'], 'write_file');
      await adapter.answerApproval(
        edit,
        request['requestId'] as String,
        'allow_once',
      );
      final completed = await wait(edit, TaskState.succeeded);
      expect(completed.data['answer'], 'Wrote allowed.txt');
      expect(
        File('${workspace.path}/allowed.txt').readAsStringSync(),
        'approved',
      );

      final cancel = await dispatch('cancel', 'write cancelled.txt rejected');
      final pending = await wait(cancel, TaskState.waitingApproval);
      await adapter.cancel('cancel', cancel);
      expect((await adapter.poll(cancel)).state, TaskState.cancelled);
      final session = SessionStore(
        store,
      ).resolveId(pending.data['sessionId'] as String);
      final finish = await _until(
        () => Session.history(
          session,
        ).where((row) => row['type'] == 'runFinished').lastOrNull,
      );
      expect(finish['status'], 'cancelled');
      expect(File('${workspace.path}/cancelled.txt').existsSync(), isFalse);
    },
  );
}
