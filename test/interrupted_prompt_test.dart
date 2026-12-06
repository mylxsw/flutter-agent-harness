import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/session.dart';
import 'package:test/test.dart';

void main() {
  for (final abrupt in [true, false]) {
    test('interrupt an actual CLI approval prompt (abrupt=$abrupt)', () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/w')..createSync();
      final note = File('${work.path}/a')..writeAsStringSync('draft');
      final dir = SessionStore(Directory('${root.path}/s')).create(work);
      List<String> command(List<String> args) => [
        'example/harness.dart',
        ...args,
        '--session',
        dir.path,
      ];
      final writer = await Process.start(
        Platform.resolvedExecutable,
        command(['send', '--message', 'replace draft with ready']),
      );
      addTearDown(() => writer.kill());
      final prompt = Completer<void>();
      writer.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((s) {
            if (s.startsWith('Approve this change?')) prompt.complete();
          });
      await prompt.future.timeout(const Duration(seconds: 25));
      if (abrupt) {
        writer.kill(
          Platform.isWindows ? ProcessSignal.sigterm : ProcessSignal.sigkill,
        );
      } else if (Platform.isWindows) {
        await Process.run(Platform.resolvedExecutable, command(['cancel']));
      } else {
        writer.kill(ProcessSignal.sigint);
      }
      final code = await writer.exitCode;
      final history = Session.history(dir).toList();
      if (abrupt) {
        expect(code, isNot(0));
        expect(history.last['type'], 'approvalRequested');
        final show = await Process.run(
          Platform.resolvedExecutable,
          command(['show']),
        );
        expect(show.stdout, contains('Awaiting approval: a'));
        // A new message reports the pending approval instead of treating it
        // as an ordinary interruption, and runs nothing.
        final send = await Process.run(
          Platform.resolvedExecutable,
          command(['send', '--message', 'report']),
        );
        expect(send.exitCode, 7, reason: '${send.stdout}${send.stderr}');
        expect(note.readAsStringSync(), 'draft');
        // Resuming asks again; only an explicit decision settles it.
        final resume = await Process.run(
          Platform.resolvedExecutable,
          command(['resume', '--decision', 'deny']),
        );
        expect(resume.exitCode, 2, reason: 'denied');
        expect(
          Session.history(dir).where((e) => e['type'] == 'approvalDecided'),
          [containsPair('approved', false)],
        );
      } else {
        expect(code, 3);
        expect(
          history.where((e) => e['type'] == 'cancelRequested'),
          hasLength(1),
        );
        expect(history.last['status'], 'cancelled');
      }
      expect(
        Session.history(
          dir,
        ).where((e) => e['type'] == 'toolStarted' && e['name'] == 'edit_file'),
        isEmpty,
      );
      expect(note.readAsStringSync(), 'draft');
    }, timeout: const Timeout(Duration(minutes: 2)));
  }
}
