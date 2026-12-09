import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';

void main() {
  test(
    'top-up resumes the same turn without repeating a completed edit',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/work')..createSync();
      final log = File('${work.path}/log.txt')..createSync();
      final store = '${work.path}/store';
      Future<ProcessResult> cli(List<String> args) => Process.run(
        Platform.resolvedExecutable,
        ['example/harness.dart', ...args, '--store', store],
      );
      final id = (await cli([
        'new',
        '--workspace',
        work.path,
      ])).stdout.toString().trim();
      final start = await cli([
        'send',
        '--id',
        id,
        '--model',
        'scripted-stream',
        '--decision',
        'approve',
        '--max-output-tokens',
        '256',
        '--token-budget',
        '5500',
        '--message',
        'append 10 to log.txt',
      ]);
      expect(start.exitCode, 7, reason: '${start.stdout} ${start.stderr}');
      expect(log.readAsLinesSync().length, inInclusiveRange(1, 9));
      final resume = await cli([
        'resume',
        '--id',
        id,
        '--decision',
        'approve',
        '--add-tokens',
        '100000',
      ]);
      expect(resume.exitCode, 0, reason: '${resume.stdout} ${resume.stderr}');
      expect(log.readAsLinesSync(), [for (var i = 1; i <= 10; i++) 'line $i']);
      final rows = File(
        '$store/$id/events.jsonl',
      ).readAsLinesSync().map(jsonDecode);
      final resumed = rows.singleWhere(
        (e) => e['type'] == 'runResumed',
      )['sequence'];
      expect(
        rows
            .where(
              (e) => e['type'] == 'modelRequested' && e['sequence'] > resumed,
            )
            .every((e) => e['provider']?['adapter'] == 'scripted-stream'),
        isTrue,
      );
      expect(rows.where((e) => e['type'] == 'runStarted'), hasLength(1));
      expect(
        rows.where(
          (e) => e['type'] == 'toolStarted' && e['name'] == 'edit_file',
        ),
        hasLength(10),
      );
    },
  );
}
