import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/durable.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:test/test.dart';

void main() {
  for (final boundary in ['approvalRequested', 'toolStarted', 'toolFinished']) {
    test('process death after durable $boundary', () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final store = Directory('${root.path}/store');
      final work = Directory('${root.path}/work')..createSync();
      final s = DurableSession(SessionStore(store).create(work));
      final child = await Process.run(Platform.resolvedExecutable, [
        'test/fixtures/crash_writer.dart',
        store.path,
        s.transcript.events.first['sessionId'] as String,
        boundary,
      ]);
      expect(
        child.exitCode,
        Platform.isWindows ? 99 : -9,
        reason: child.stderr.toString(),
      );
      final receipt = File('${work.path}/receipt');
      expect(receipt.existsSync(), boundary == 'toolFinished');
      expect(s.transcript.events.last['type'], boundary);
      final journal = File('${s.directory.path}/events.jsonl');
      journal.writeAsBytesSync([123, 34, 0xc3], mode: FileMode.append);
      Future<TurnOutcome> submit(String id) => s.submit(
        id,
        id == 'crash' ? 'Create receipt' : 'Continue',
        (h, t) async => Reply.answer('Done'),
        (e) async => fail('Unexpected approval'),
      );
      expect((await submit('crash')).status, 'interrupted');
      if (boundary == 'toolStarted') {
        await expectLater(submit('continue'), throwsA(isA<UnknownEffect>()));
        final result = await Process.run(Platform.resolvedExecutable, [
          'example/harness.dart',
          'resolve',
          '--store',
          store.path,
          '--id',
          s.transcript.events.first['sessionId'] as String,
          '--call',
          s.transcript.events.last['toolCallId'],
        ]);
        expect(result.exitCode, 0, reason: result.stderr.toString());
        expect(
          s.transcript.events
              .where((e) => e['type'] == 'toolReconciled')
              .single['observedVersion'],
          'absent',
        );
      }
      if (boundary == 'approvalRequested') {
        // An unanswered approval is not an ordinary interruption: the next
        // message stops at it instead of running past it.
        final paused = await submit('continue');
        expect(paused.status, 'paused');
        expect(s.transcript.pause!['reason'], 'awaitingApproval');
        expect(receipt.existsSync(), isFalse);
        expect((await s.cancelPaused('drop')), isNotNull);
      }
      expect((await submit('continue')).status, 'completed');
      expect(receipt.existsSync(), boundary == 'toolFinished');
      expect(
        s.transcript.events.where((e) => e['type'] == 'toolStarted').length,
        boundary == 'approvalRequested' ? 0 : 1,
      );

      expect(
        journal.readAsLinesSync().map(jsonDecode).length,
        s.transcript.events.length,
      );
    });
  }

  for (final approve in [false, true]) {
    test('an approval left open by a crash is asked again and runs only if '
        '${approve ? 'approved' : 'denied stays unrun'}', () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final store = Directory('${root.path}/store');
      final work = Directory('${root.path}/work')..createSync();
      final s = DurableSession(SessionStore(store).create(work));
      final child = await Process.run(Platform.resolvedExecutable, [
        'test/fixtures/crash_writer.dart',
        store.path,
        s.transcript.events.first['sessionId'] as String,
        'approvalRequested',
      ]);
      expect(child.exitCode, Platform.isWindows ? 99 : -9);
      final receipt = File('${work.path}/receipt');
      // Opening the session records the pause; nothing runs.
      expect(await s.recover(), isTrue);
      expect(await s.recover(), isFalse);
      final pause = s.transcript.pause!;
      expect(pause['reason'], 'awaitingApproval');
      expect(pause['checkpoint']['next']['calls'].single['name'], 'write_file');
      expect(receipt.existsSync(), isFalse);
      final asked = <Json>[];
      final outcome = await s.submit(
        'review',
        '',
        (h, t) async => Reply.answer('Done'),
        (e) async {
          asked.add(e);
          return approve;
        },
        resume: true,
      );
      expect(outcome.status, 'completed');
      expect(asked.single['name'], 'write_file');
      expect(receipt.existsSync(), approve);
      final decided = s.transcript.events.where(
        (e) => e['type'] == 'approvalDecided',
      );
      expect(decided.single['approved'], approve);
      expect(
        s.transcript.events.where((e) => e['type'] == 'toolStarted').length,
        approve ? 1 : 0,
      );
    });
  }
}
