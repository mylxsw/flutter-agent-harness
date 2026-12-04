import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';

void main() {
  test(
    'denied input, duplicate mismatch, idle cancellation and session summary',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/w')..createSync();
      final file = File('${work.path}/a')..writeAsStringSync('draft');
      Future<ProcessResult> cli(List<String> args) => Process.run(
        Platform.resolvedExecutable,
        ['example/harness.dart', ...args, '--store', '${root.path}/s'],
      );
      final id = (await cli([
        'new',
        '--workspace',
        work.path,
      ])).stdout.toString().trim();
      final target = ['--id', id];
      final command = [
        'send',
        ...target,
        '--request-id',
        'r',
        '--message',
        'replace draft with ready',
        '--decision',
        'deny',
      ];
      expect((await cli(command)).exitCode, 2);
      final log = File('${root.path}/s/$id/events.jsonl');
      final bytes = log.readAsBytesSync(), mtime = log.lastModifiedSync();
      expect((await cli(command)).exitCode, 2);
      final mismatch = await cli([
        'send',
        ...target,
        '--request-id',
        'r',
        '--message',
        'report',
      ]);
      expect(mismatch.exitCode, 1);
      expect(mismatch.stderr, contains('different input'));
      expect(
        (await cli(['cancel', ...target])).stdout,
        contains('No active turn'),
      );
      expect((await cli(['show', ...target])).exitCode, 0);
      expect(jsonDecode((await cli(['list'])).stdout)['turns'], 1);
      expect(log.readAsBytesSync(), bytes);
      expect(log.lastModifiedSync(), mtime);
      final report = await cli(['send', ...target, '--message', 'report']);
      expect(report.stdout, contains('a: {status: denied}'));
      final help = await cli([
        'send',
        ...target,
        '--message',
        'translate everything',
      ]);
      expect(help.exitCode, 0);
      expect(help.stdout, contains('replace OLD with NEW'));
      expect(file.readAsStringSync(), 'draft');
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
