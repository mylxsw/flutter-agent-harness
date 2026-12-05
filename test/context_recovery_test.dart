import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';

void main() {
  test(
    'large reads are elided and a reopened task can recall compacted instructions',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/work')..createSync();
      File('${work.path}/big.txt').writeAsStringSync('0123456789' * 4000);
      Future<ProcessResult> cli(List<String> args) => Process.run(
        Platform.resolvedExecutable,
        ['example/harness.dart', ...args, '--store', '${root.path}/store'],
      );
      final id = (await cli([
        'new',
        '--workspace',
        work.path,
      ])).stdout.toString().trim();
      Future<ProcessResult> send(String task) => cli([
        'send',
        '--id',
        id,
        '--model',
        'scripted-stream',
        '--context-window',
        '6000',
        '--max-output-tokens',
        '512',
        '--message',
        task,
      ]);
      expect((await send('remember indigo')).exitCode, 0);
      final bulk = await send('bulk big.txt 30');
      expect(
        bulk.exitCode,
        0,
        reason:
            '${bulk.stderr} ${bulk.stdout.toString().split('\n').reversed.take(3)}',
      );
      expect(bulk.stdout, contains('Read 30 times'));
      final recall = await send('recall indigo');
      expect(recall.stdout, contains('Found at sequence '));
      final rows = File(
        '${root.path}/store/$id/events.jsonl',
      ).readAsLinesSync().map(jsonDecode).toList();
      expect(rows.where((r) => r['type'] == 'contextReduced'), isNotEmpty);
      final compact = rows
          .where((r) => r['type'] == 'compactionCommitted')
          .last;
      expect(compact['fromSequence'], 1);
      expect(
        compact['pinned'],
        contains(rows.firstWhere((r) => r['type'] == 'runStarted')['sequence']),
      );
    },
  );
}
