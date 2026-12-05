import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';

void main() {
  test(
    'manual compaction preserves original history and an inspection dry run writes nothing',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/work')..createSync();
      File('${work.path}/note.txt').writeAsStringSync('note' * 200);
      final store = '${root.path}/store';
      Future<ProcessResult> cli(List<String> args) => Process.run(
        Platform.resolvedExecutable,
        ['example/harness.dart', ...args, '--store', store],
      );
      final id = (await cli([
        'new',
        '--workspace',
        work.path,
      ])).stdout.toString().trim();
      expect(
        (await cli([
          'send',
          '--id',
          id,
          '--model',
          'scripted-stream',
          '--message',
          'work 8 on note.txt',
        ])).exitCode,
        0,
      );
      final journal = File('$store/$id/events.jsonl'),
          original = journal.readAsStringSync();
      final dry = await cli([
        'compact',
        '--id',
        id,
        '--mechanical',
        '--dry-run',
        '--context-window',
        '5000',
        '--max-output-tokens',
        '256',
      ]);
      expect(dry.exitCode, 0, reason: dry.stderr.toString());
      expect(journal.readAsStringSync(), original);
      final compact = await cli([
        'compact',
        '--id',
        id,
        '--mechanical',
        '--context-window',
        '5000',
        '--max-output-tokens',
        '256',
      ]);
      expect(compact.exitCode, 0, reason: compact.stderr.toString());
      final rows = journal.readAsLinesSync().map(jsonDecode);
      final commit = rows.singleWhere(
        (e) => e['type'] == 'compactionCommitted',
      );
      expect(commit['method'], 'mechanical');
      expect(commit['fromSequence'], 1);
      expect(journal.readAsStringSync(), startsWith(original));
      final view = jsonDecode((await cli(['context', '--id', id])).stdout);
      expect(view['latestCompaction'], commit['compactionId']);
      expect(view['units'], lessThan(18));
    },
  );
}
