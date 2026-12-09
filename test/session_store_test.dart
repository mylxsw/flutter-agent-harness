import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/continuations.dart';
import 'package:flutter_agent_harness/durable.dart';
import 'package:flutter_agent_harness/inputs.dart';
import 'package:flutter_agent_harness/policy_host.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:flutter_agent_harness/transcript.dart';
import 'package:test/test.dart';

void main() {
  test('creates, reopens and branches a session in the workspace', () async {
    final workspace = Directory(
      Directory.systemTemp.createTempSync().resolveSymbolicLinksSync(),
    );
    addTearDown(() => workspace.deleteSync(recursive: true));
    final store = SessionStore(
      Directory('${workspace.path}/.local/share/flutter-agent-harness/store'),
    );
    final source = store.create(workspace);
    final id = Session.history(source).first['sessionId'] as String;
    const prompt = 'Remember the original prompt';

    Future<void> turn(
      Directory directory,
      String request,
      String message,
      Model model,
    ) async {
      final session = DurableSession(directory, store: store);
      try {
        final result = await session.submit(request, message, model, (_) async {
          return false;
        });
        expect(result.status, 'completed');
        expect(result.answer, 'OK');
      } finally {
        await session.close();
      }
    }

    await turn(source, 'first', prompt, (_, _) async => Reply.answer('OK'));
    await turn(store.resolveId(id), 'second', 'Continue', (history, _) async {
      expect(history, contains(containsPair('text', prompt)));
      return Reply.answer('OK');
    });
    final reply = Session.history(
      source,
    ).firstWhere((row) => row['type'] == 'modelResponded');
    final branch = store.branch(workspace, id, reply['sequence'] as int);
    await turn(branch, 'third', 'Continue the branch', (history, _) async {
      expect(history, contains(containsPair('text', prompt)));
      expect(history, isNot(contains(containsPair('text', 'Continue'))));
      return Reply.answer('OK');
    });
    expect(
      store.list().map((entry) => entry.path),
      unorderedEquals([source.path, branch.path]),
    );
  });
  test(
    'branches at user, steering, and assistant message boundaries',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/work')..createSync();
      final other = Directory('${root.path}/other')..createSync();
      final store = SessionStore(Directory('${root.path}/store'));
      final source = store.create(work);
      final writer = await SessionWriter.open(source);
      const runId = 'original-turn';
      const attemptId = '0123456789abcdef0123456789abcdef';
      void record(String type, Map<String, Object?> fields) {
        writer.record({'type': type, 'runId': runId, ...fields});
      }

      late int user, steer, externalSteer, preamble, reply;
      try {
        record('runStarted', {'message': 'original prompt'});
        user = writer.length;
        record('inputReceived', {'kind': 'queue', 'inputId': 'pending'});
        record('grantRecorded', {'grantId': 'original-only'});
        record('inputReceived', {
          'kind': 'steer',
          'source': InputInbox.terminalSteering,
          'inputId': 'steer',
          'text': 'original steering',
        });
        record('inputReceived', {
          'kind': 'steer',
          'inputId': 'external',
          'text': 'external steering',
        });
        record('inputApplied', {
          'kind': 'steer',
          'source': InputInbox.terminalSteering,
          'inputId': 'steer',
          'text': 'original steering',
        });
        steer = writer.length;
        record('inputApplied', {
          'kind': 'steer',
          'inputId': 'external',
          'text': 'external steering',
        });
        externalSteer = writer.length;
        final ref = FileContinuations(source).save(attemptId, 'fixture', [
          {'type': 'signed', 'value': 'fixture data'},
        ]);
        record('modelResponded', {
          'attemptId': attemptId,
          'continuation': ref,
          'kind': 'call',
          'content': 'assistant preamble',
        });
        preamble = writer.length;
        final call = {
          'toolCallId': 'call',
          'name': 'read_file',
          'arguments': {},
        };
        record('toolProposed', call);
        record('toolFinished', {
          ...call,
          'result': {'content': 'contents'},
        });
        record('modelResponded', {
          'kind': 'answer',
          'text': 'assistant answer',
        });
        reply = writer.length;
        record('runFinished', {
          'status': 'completed',
          'answer': 'assistant answer',
        });
        writer.record({
          'type': 'runStarted',
          'runId': 'later-turn',
          'message': 'later user message',
        });
      } finally {
        writer.close();
      }
      final file = File('${source.path}/events.jsonl');
      final original = file.readAsBytesSync();
      final id = writer.sessionId;
      for (final sequence in [-1, 0, 1, steer - 1, preamble + 1, reply + 20]) {
        expect(() => store.branch(work, id, sequence), throwsFormatException);
      }
      expect(() => store.branch(other, id, user), throwsFormatException);
      expect(store.list(), hasLength(1));
      for (final (sequence, text) in [
        (user, 'original prompt'),
        (steer, 'original steering'),
        (externalSteer, 'external steering'),
        (preamble, 'assistant preamble'),
        (reply, 'assistant answer'),
      ]) {
        final branch = store.branch(work, id, sequence);
        final rows = Session.history(branch).toList();
        final state = Transcript.fold(rows);
        expect(state.unfinished, isEmpty);
        expect(state.pause, isNull);
        expect(
          state.workspace,
          Transcript.fold(Session.history(source)).workspace,
        );
        expect(state.modelHistory().last['text'], text);
        expect(rows.last['sourceSequence'], sequence);
        expect(rows.last['sourceSessionId'], id);
        expect(
          rows.any((row) => row['message'] == 'later user message'),
          isFalse,
        );
        expect(sessionGrants(rows), isEmpty);
        if (sequence >= steer) {
          final omitted = rows.where((r) => r['type'] == 'branchInputOmitted');
          expect(omitted, hasLength(sequence == steer ? 2 : 1));
          expect(omitted.every((r) => !r.containsKey('inputId')), isTrue);
        }
        if (sequence == steer) {
          expect(rows.any((r) => r['text'] == 'external steering'), isFalse);
        }
        if (sequence == reply) {
          final restored = state.modelHistory(
            restoreContinuation: (event) =>
                FileContinuations(branch).read(event, 'fixture'),
          );
          expect(
            restored.singleWhere((m) => m['calls'] != null)['continuation'],
            isNotNull,
          );
        }
        final reopened = await SessionWriter.open(branch);
        try {
          expect(reopened.sessionId, isNot(id));
          expect(reopened.length, rows.length);
          reopened.record({'type': 'sample', 'value': 'branch only'});
        } finally {
          reopened.close();
        }
      }
      expect(file.readAsBytesSync(), original);
      expect(store.list(), hasLength(6));
    },
  );

  test(
    'writer claim, feed resubscription, partial bytes and invalid sequence',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/work')..createSync();
      final dir = SessionStore(Directory('${root.path}/store')).create(work);
      final writer = await SessionWriter.open(dir);
      try {
        await expectLater(SessionWriter.open(dir), throwsA(isA<SessionBusy>()));
        final feed = SessionFeed(dir);
        final pending = feed.events(after: 1, follow: true).first;
        writer.record({'type': 'sample'});
        expect((await pending)['sequence'], 2);
        writer.record({'type': 'next'});
        expect((await feed.events(after: 2).single)['sequence'], 3);
      } finally {
        writer.close();
      }
      final file = File('${dir.path}/events.jsonl');
      final committed = file.readAsBytesSync();
      file.writeAsBytesSync([123, 34, 0xc3], mode: FileMode.append);
      expect((await Session.historyAsync(dir)).map((row) => row['sequence']), [
        1,
        2,
        3,
      ]);
      file.writeAsBytesSync(committed);
      file.writeAsStringSync(
        '${jsonEncode({'sequence': 7})}\n',
        mode: FileMode.append,
      );
      final original = file.readAsBytesSync();
      await expectLater(SessionWriter.open(dir), throwsFormatException);
      await expectLater(
        SessionFeed(dir).events().drain<void>(),
        throwsFormatException,
      );
      expect(file.readAsBytesSync(), original);
    },
  );
}
