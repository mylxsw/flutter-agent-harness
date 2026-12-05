import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';

void main() {
  test(
    'an invalid model summary falls back to recorded evidence within the same budget',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/work')..createSync();
      File('${work.path}/big.txt').writeAsStringSync('abcd' * 4000);
      final store = '${root.path}/store';
      Future<ProcessResult> cli(List<String> args) => Process.run(
        Platform.resolvedExecutable,
        ['example/harness.dart', ...args, '--store', store],
        environment: {'HARNESS_TEST_MODEL_FAULT': 'summaryInvalid@*'},
      );
      final id = (await cli([
        'new',
        '--workspace',
        work.path,
      ])).stdout.toString().trim();
      final run = await cli([
        'send',
        '--id',
        id,
        '--model',
        'scripted-stream',
        '--context-window',
        '5000',
        '--max-output-tokens',
        '256',
        '--token-budget',
        '200000',
        '--message',
        'bulk big.txt 22',
      ]);
      expect(run.exitCode, 0, reason: run.stderr.toString());
      final rows = File(
        '$store/$id/events.jsonl',
      ).readAsLinesSync().map(jsonDecode).toList();
      final fallback = rows.firstWhere((e) => e['type'] == 'compactionFailed');
      expect(fallback['fallback'], 'mechanical');
      expect(
        rows.firstWhere((e) => e['type'] == 'compactionCommitted')['method'],
        'mechanical',
      );
      final attempt = rows.firstWhere(
        (e) => e['type'] == 'modelRequested' && e['purpose'] == 'compaction',
      )['attemptId'];
      final reserve = rows.singleWhere(
        (e) => e['type'] == 'budgetReserved' && e['attemptId'] == attempt,
      );
      expect(
        rows.where(
          (e) =>
              e['type'] == 'budgetSettled' &&
              e['reservationId'] == reserve['reservationId'],
        ),
        hasLength(1),
      );
      expect(rows.last['answer'], 'Read 22 times');
    },
  );
}
