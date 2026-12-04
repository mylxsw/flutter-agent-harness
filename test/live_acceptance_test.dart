import 'dart:io';
import 'package:test/test.dart';

void main() {
  test(
    'credentialed live session edits, reports from evidence and continues',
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
      Future<void> send(String message) async {
        final r = await cli([
          'send',
          '--id',
          id,
          '--message',
          message,
          '--model',
          'live',
          '--provider',
          'openai',
          '--decision',
          'approve',
        ]);
        expect(r.exitCode, 0, reason: r.stdout.toString());
      }

      await send(
        'Find draft in note.txt. Read it and edit draft to ready. Preserve every other byte.',
      );
      expect(note.readAsStringSync(), 'Status: ready\n');
      final mtime = note.lastModifiedSync();
      await send(
        'Report the previous edit result and version using only the recorded evidence. Do not call tools.',
      );
      expect(note.lastModifiedSync(), mtime);
      await send(
        'Read note.txt again. Edit ready to done. Preserve every other byte.',
      );
      expect(note.readAsStringSync(), 'Status: done\n');
    },
    tags: 'live',
    skip: Platform.environment.containsKey('OPENAI_API_KEY')
        ? false
        : 'OPENAI_API_KEY is absent',
    timeout: const Timeout(Duration(minutes: 6)),
  );
}
