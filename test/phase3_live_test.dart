import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';
import 'package:path/path.dart' as p;

void main() {
  test(
    'a live coding model repairs the failing offline check under acceptEdits',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory(p.join(root.path, 'work'))..createSync();
      for (final name in ['calc.dart', 'check.dart'])
        File('test/fixtures/phase3/$name').copySync(p.join(work.path, name));
      final check = File(p.join(work.path, 'check.dart')),
          original = check.readAsBytesSync();
      Future<ProcessResult> cli(List<String> args) =>
          Process.run(Platform.resolvedExecutable, [
            'example/harness.dart',
            ...args,
            '--store',
            p.join(root.path, 'store'),
          ]);
      final id = (await cli([
        'new',
        '--workspace',
        work.path,
      ])).stdout.toString().trim();
      final turn = await cli([
        'send',
        '--id',
        id,
        '--permission-mode',
        'acceptEdits',
        '--model',
        'live',
        '--provider',
        'openai',
        '--decision',
        'approve',
        '--message',
        "Run dart check.dart first. Fix the bug in calc.dart with a targeted edit, then run dart check.dart again. Preserve check.dart.",
      ]);
      expect(turn.exitCode, 0, reason: turn.stderr.toString());
      expect(check.readAsBytesSync(), original);
      final results = File(p.join(root.path, 'store', id, 'events.jsonl'))
          .readAsLinesSync()
          .map(jsonDecode)
          .where((e) => e['type'] == 'toolFinished')
          .toList();
      final verification = await Process.run(Platform.resolvedExecutable, [
        'check.dart',
      ], workingDirectory: work.path);
      expect(
        verification.exitCode,
        0,
        reason: [
          'The independent post-edit check failed.',
          for (final r in results)
            "${r['name']}: ${r['result']['status']} (${r['result']['reason'] ?? r['result']['exitCode'] ?? '-'})",
        ].join('\n'),
      );
      final failed = results.indexWhere(
        (e) => e['name'] == 'run_command' && e['result']['exitCode'] == 1,
      );
      final edit = results.indexWhere(
        (e) => e['name'] == 'edit_file' && e['result']['status'] == 'ok',
        failed + 1,
      );
      expect(failed, greaterThanOrEqualTo(0));
      expect(edit, greaterThan(failed));
      expect(
        results
            .skip(edit + 1)
            .any(
              (e) => e['name'] == 'run_command' && e['result']['exitCode'] == 0,
            ),
        true,
      );
    },
    tags: ['live'],
    skip: (Platform.environment['OPENAI_API_KEY'] ?? '').isEmpty
        ? 'Set OPENAI_API_KEY to run live acceptance.'
        : false,
    timeout: const Timeout(Duration(minutes: 10)),
  );
}
