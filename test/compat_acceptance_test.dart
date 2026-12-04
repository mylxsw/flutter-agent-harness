import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';

void main() {
  test(
    'legacy demo attaches once and both clients replay and continue',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = '${root.path}/w', session = '${root.path}/s';
      Future<ProcessResult> cli(String entry, List<String> args) => Process.run(
        Platform.resolvedExecutable,
        ['example/$entry.dart', ...args, '--session', session],
      );
      for (final action in ['init', 'run']) {
        final r = await cli('demo', [
          action,
          '--workspace',
          work,
          '--decision',
          'approve',
        ]);
        expect(r.exitCode, 0, reason: r.stderr.toString());
      }
      final journal = File('$session/events.jsonl');
      final old = journal.readAsStringSync();
      expect((await cli('harness', ['events'])).stdout, old);
      expect((await cli('harness', ['show'])).stdout, contains('History'));
      final before = File('$work/note.txt').lastModifiedSync();
      final report = await cli('harness', [
        'send',
        '--workspace',
        work,
        '--message',
        'report',
      ]);
      expect(report.exitCode, 0, reason: report.stderr.toString());
      expect(report.stdout, contains('note.txt: {status: ok, version:'));
      expect(File('$work/note.txt').lastModifiedSync(), before);
      final edit = await cli('harness', [
        'send',
        '--message',
        'replace ready with done',
        '--decision',
        'approve',
      ]);
      expect(edit.exitCode, 0, reason: edit.stderr.toString());
      expect(File('$work/note.txt').readAsStringSync(), 'Status: done\n');
      expect(journal.readAsStringSync(), startsWith(old));
      expect(
        journal
            .readAsLinesSync()
            .map(jsonDecode)
            .where((e) => e['type'] == 'sessionAttached'),
        hasLength(1),
      );
      expect((await cli('demo', ['replay'])).exitCode, 0);
      final start = old
          .split('\n')
          .indexWhere(
            (s) =>
                s.contains('"type":"toolStarted"') &&
                s.contains('"name":"edit_file"'),
          );
      journal.writeAsStringSync(
        '${old.split('\n').take(start + 1).join('\n')}\n',
      );
      expect(
        (await cli('harness', [
          'send',
          '--workspace',
          work,
          '--message',
          'report',
        ])).exitCode,
        5,
      );
      final call =
          jsonDecode(journal.readAsLinesSync().last)['toolCallId'] as String;
      final resolved = await cli('harness', [
        'resolve',
        '--workspace',
        work,
        '--call',
        call,
      ]);
      expect(resolved.exitCode, 0, reason: resolved.stderr.toString());
      expect(jsonDecode(resolved.stdout)['outcome'], 'diverged');
      expect(File('$work/note.txt').readAsStringSync(), 'Status: done\n');
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
