import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';

void liveProvider(String provider, String credential) {
  test(
    '$provider reads and edits a disposable workspace through the native API',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/work')..createSync();
      final note = File('${work.path}/note.txt')
        ..writeAsStringSync('Status: draft\n');
      Future<ProcessResult> cli(List<String> args) => Process.run(
        Platform.resolvedExecutable,
        ['example/harness.dart', ...args, '--store', '${root.path}/store'],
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
        'live',
        '--provider',
        provider,
        '--stream',
        'on',
        '--decision',
        'approve',
        '--message',
        'Read note.txt. Use edit_file to replace draft with ready. Preserve the final LF and every other byte.',
      ]);
      expect(run.exitCode, 0, reason: run.stderr.toString());
      expect(note.readAsBytesSync(), utf8.encode('Status: ready\n'));
      final rows = File(
        '${root.path}/store/$id/events.jsonl',
      ).readAsLinesSync().map(jsonDecode);
      expect(
        rows.where(
          (r) =>
              r['type'] == 'toolFinished' &&
              r['name'] == 'edit_file' &&
              r['result']['status'] == 'ok',
        ),
        hasLength(1),
      );
    },
    tags: 'live',
    skip: (Platform.environment[credential] ?? '').isEmpty
        ? '$credential is absent'
        : false,
    timeout: const Timeout(Duration(minutes: 6)),
  );
}
