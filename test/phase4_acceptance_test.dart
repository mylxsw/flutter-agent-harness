import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';

void main() {
  test(
    'a question survives process exit and resumes the paused turn',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/work')..createSync();
      Future<ProcessResult> cli(List<String> args) => Process.run(
        Platform.resolvedExecutable,
        ['example/harness.dart', ...args, '--store', '${root.path}/store'],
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
        '--non-interactive',
        '--message',
        'ask Proceed? options yes|no',
      ]);
      expect(start.exitCode, 8, reason: '${start.stdout} ${start.stderr}');
      final question = jsonDecode(
        (await cli(['questions', '--id', id])).stdout.toString(),
      );
      expect(question['status'], 'pending');
      expect(
        (await cli([
          'answer',
          '--id',
          id,
          '--question',
          question['questionId'],
          '--choice',
          'yes',
        ])).exitCode,
        0,
      );
      final resume = await cli([
        'resume',
        '--id',
        id,
        '--model',
        'scripted-stream',
      ]);
      expect(resume.exitCode, 0, reason: resume.stderr.toString());
      expect(resume.stdout, contains('Answer: yes'));
    },
  );
}
