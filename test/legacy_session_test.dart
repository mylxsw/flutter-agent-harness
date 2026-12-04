import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';

void main() {
  test(
    'catalog discovers old JSONL by recorded ID and opens it read-only',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final dir = Directory('${root.path}/session-a')..createSync();
      final journal = File('${dir.path}/events.jsonl');
      const id = '0123456789abcdef0123456789abcdef';
      final record = {
        'schemaVersion': 1,
        'sessionId': id,
        'runId': 'r',
        'sequence': 1,
        'type': 'runStarted',
        'message': 'Inspect',
      };
      final bytes = [...utf8.encode('${jsonEncode(record)}\n'), 123, 34, 0xc3];
      journal.writeAsBytesSync(bytes);
      Future<ProcessResult> cli(List<String> args) => Process.run(
        Platform.resolvedExecutable,
        ['example/harness.dart', ...args, '--store', root.path],
      );
      final list = await cli(['list']);
      expect(jsonDecode(list.stdout)['sessionId'], id);
      final open = await cli(['events', '--id', id]);
      expect(jsonDecode(open.stdout), record);
      expect(
        (await cli([
          'send',
          '--id',
          id,
          '--request-id',
          'next',
          '--message',
          'continue',
        ])).exitCode,
        isNot(0),
      );
      expect(journal.readAsBytesSync(), bytes);
      expect(dir.listSync(), hasLength(1));
    },
  );
}
