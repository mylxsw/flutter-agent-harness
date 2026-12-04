import 'dart:io';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter_agent_harness/session.dart';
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
        'Find draft in note.txt. Read it and edit draft to ready. Preserve every other byte, including the single final LF (0x0A). The replacement content must end with that LF.',
      );
      expect(note.readAsStringSync(), 'Status: ready\n');
      final session = Directory('${root.path}/store/$id');
      final edit = Session.history(session).lastWhere(
        (e) => e['type'] == 'toolFinished' && e['name'] == 'edit_file',
      );
      final version = sha256.convert(note.readAsBytesSync()).toString();
      expect(edit['result'], containsPair('version', version));
      expect(edit['result'], containsPair('status', 'ok'));
      expect(note.readAsBytesSync(), utf8.encode('Status: ready\n'));
      final cursor = Session.history(session).length;
      final mtime = note.lastModifiedSync();
      await send(
        'Report the edited path, literal result status, and full SHA-256 version from the previous edit result. Use only recorded evidence. Do not call tools.',
      );
      final report = Session.history(session).skip(cursor).toList();
      expect(report.where((e) => e['type'] == 'toolProposed'), isEmpty);
      final answer =
          report.singleWhere((e) => e['type'] == 'runFinished')['answer']
              as String;
      expect(answer, contains('note.txt'));
      expect(answer, matches(RegExp(r'\bok\b', caseSensitive: false)));
      expect(answer, contains(version));
      expect(note.lastModifiedSync(), mtime);
      await send(
        'Read note.txt again. Edit ready to done. Preserve every other byte, including the single final LF (0x0A). The replacement content must end with that LF.',
      );
      expect(note.readAsStringSync(), 'Status: done\n');
      expect(note.readAsBytesSync(), utf8.encode('Status: done\n'));
    },
    tags: 'live',
    skip: Platform.environment.containsKey('OPENAI_API_KEY')
        ? false
        : 'OPENAI_API_KEY is absent',
    timeout: const Timeout(Duration(minutes: 6)),
  );
}
