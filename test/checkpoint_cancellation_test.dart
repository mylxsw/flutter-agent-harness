import 'dart:io';
import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleStore;

void main() {
  test('stall after denial never retries an allowed sibling', () async {
    final sessions = Sessions(ExampleStore());
    final root = Directory.systemTemp.createTempSync();
    addTearDown(() => root.deleteSync(recursive: true));
    final repository = sessions.session(
      await sessions.create(workspace: Workspace(root).root),
    );
    final policy = PolicyOptions(
      decideWithReason: (_) async =>
          const ApprovalDecision('deny', reason: 'revise'),
    );
    final executed = <String>[];
    for (final resume in [false, true]) {
      final target = DurableSession.stored(repository, suppliedWorkspace: root);
      try {
        final result = await target.submit(
          newId(),
          resume ? '' : 'go',
          (messages, _) async {
            if (!resume)
              return Reply.calls([
                RequestedTool('write_file', {'path': 'a', 'content': 'a'}),
                RequestedTool('read_file', {'path': 'a'}),
              ]);
            expect(messages.last['result'], {
              'status': 'skipped',
              'reason': 'approvalDenied',
            });
            return Reply.answer('revised');
          },
          (_) async => true,
          policy: policy,
          resume: resume,
          stallRepeat: 1,
          onEvent: (row) {
            if (row['type'] == 'toolStarted') executed.add(row['name']);
          },
        );
        expect(result.status, resume ? 'completed' : 'paused');
      } finally {
        await target.close();
      }
    }
    expect(executed, isEmpty);
  });

  test(
    'file cancellation converges at every committed line, even on direct resume',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final store = SessionStore(Directory('${root.path}/store'));
      final dir = store.create(Directory('${root.path}/work')..createSync());
      final file = File('${dir.path}/events.jsonl');
      final target = DurableSession(dir, store: store);
      final run = newId();
      final writer = await target.repository.open();
      final calls = [
        for (final id in ['a', 'b'])
          {'name': 'work', 'arguments': <String, dynamic>{}, 'toolCallId': id},
      ];
      writer.record({'type': 'runStarted', 'runId': run, 'message': 'go'});
      writer.record({
        'type': 'runPaused',
        'reason': 'deadline',
        'runId': run,
        'checkpoint': {
          'next': {
            'kind': 'toolCalls',
            'calls': calls,
            'toolCallIds': ['a', 'b'],
          },
        },
      });
      await writer.close();
      final prefix = file.readAsLinesSync().length;
      await target.cancelPaused('original');
      await target.close();
      final rows = file.readAsLinesSync();
      expect(rows.length, prefix + 4);
      var executions = 0;
      for (var n = prefix + 1; n < rows.length; n++) {
        for (final action in ['resume', 'recover', 'cancel']) {
          file.writeAsStringSync('${rows.take(n).join("\n")}\n', flush: true);
          final reopened = DurableSession(dir, store: store);
          try {
            switch (action) {
              case 'resume':
                await expectLater(
                  reopened.submit(
                    newId(),
                    '',
                    (_, _) async => Reply.answer('wrong'),
                    (_) async => true,
                    resume: true,
                    tools: {
                      'work': Tool((_) {
                        executions++;
                        return {'status': 'ok'};
                      }),
                    },
                  ),
                  throwsStateError,
                );
              case 'recover':
                expect(await reopened.recover(), isTrue);
              case 'cancel':
                expect(await reopened.cancelPaused('repeat'), run);
            }
            expect(await reopened.recover(), isFalse);
            final state = reopened.transcript;
            expect(state.pause, isNull);
            expect(state.finishes[run]?['requestId'], 'original');
            expect(state.finishes[run]?['status'], 'cancelled');
            expect(state.calls.values.map((e) => e['result']['status']), [
              'cancelled',
              'cancelled',
            ]);
            expect(state.events, hasLength(rows.length));
          } finally {
            await reopened.close();
          }
        }
      }
      expect(executions, 0);
    },
  );
}
