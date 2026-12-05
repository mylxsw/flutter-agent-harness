import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';

void main() {
  test(
    'host tool restrictions and question lifetimes survive CLI dispatch',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/work')..createSync(),
          store = '${root.path}/store';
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
        '--non-interactive',
        '--message',
        'ask Hello?',
      ];
      final disabled = await cli([...send, '--disable-tool', 'ask_user']);
      expect(disabled.exitCode, 1);
      final run = await cli([...send, '--question-timeout', '60s']);
      expect(run.exitCode, 8);
      final q = jsonDecode((await cli(['questions', '--id', id])).stdout);
      expect(
        DateTime.parse(
          q['expiresAt'],
        ).difference(DateTime.now().toUtc()).inSeconds,
        inInclusiveRange(20, 60),
      );
    },
  );
}
