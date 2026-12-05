import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';

void main() {
  test(
    'a session budget applies across turns and context inspection leaves the journal intact',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/work')..createSync();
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
      final send = [
        'send',
        '--id',
        id,
        '--model',
        'scripted-stream',
        '--max-output-tokens',
        '256',
        '--message',
        'report',
      ];
      final set = await cli(['budget', 'set', '--id', id, '--tokens', '2400']);
      expect(set.exitCode, 0, reason: set.stderr.toString());
      expect((await cli(send)).exitCode, 0);
      expect((await cli(send)).exitCode, 7);
      final journal = File('$store/$id/events.jsonl'),
          before = journal.readAsStringSync();
      final context = await cli(['context', '--id', id]);
      expect(context.exitCode, 0, reason: context.stderr.toString());
      expect(jsonDecode(context.stdout)['estimate']['total'], isPositive);
      expect(journal.readAsStringSync(), before);
    },
  );
}
