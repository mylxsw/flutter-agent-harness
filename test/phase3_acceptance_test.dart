import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  test(
    'a failing check is repaired with bounded approval, reused after restart and revoked',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final workspace = Directory(p.join(root.path, 'work'))..createSync();
      for (final file in Directory(
        'test/fixtures/phase3',
      ).listSync().whereType<File>()) {
        file.copySync(p.join(workspace.path, p.basename(file.path)));
      }
      Future<ProcessResult> cli(List<String> args, [String input = '']) async {
        final child = await Process.start(Platform.resolvedExecutable, [
          'example/harness.dart',
          ...args,
          '--store',
          p.join(root.path, 'store'),
        ]);
        final output = utf8.decoder.bind(child.stdout).join();
        final errors = utf8.decoder.bind(child.stderr).join();
        child.stdin.write(input);
        await child.stdin.close();
        return ProcessResult(
          child.pid,
          await child.exitCode,
          await output,
          await errors,
        );
      }

      final target = ['--workspace', workspace.path];
      final id = (await cli(['new', ...target])).stdout.toString().trim();
      List<String> send(String task) => ['send', '--id', id, '--message', task];
      final fix = await cli(
        send(
          'fix calc.dart replacing a - b with a + b then run dart check.dart',
        ),
        'a\ny\n',
      );
      expect(fix.stdout, contains('Approve this command?'));
      expect(fix.stdout, contains('Approve this change?'));
      expect(fix.stdout, contains('Check passed (exit 0)'));
      expect(
        File(p.join(workspace.path, 'calc.dart')).readAsStringSync(),
        'int add(int a, int b) => a + b;\n',
      );
      final again = await cli(send('run dart check.dart'));
      expect(again.stdout, contains('exit 0: PASS'));
      expect(again.stdout, isNot(contains('approvalRequested')));
      final rule = jsonDecode((await cli(['rules', 'list', ...target])).stdout);
      final simulation = await cli([
        'policy',
        'simulate',
        ...target,
        '--tool',
        'run_command',
        '--arguments',
        '{"executable":"dart","args":["check.dart"]}',
      ]);
      expect(
        jsonDecode(simulation.stdout)['deciding']['ruleId'],
        rule['ruleId'],
      );
      expect(
        (await cli([
          'rules',
          'revoke',
          ...target,
          '--rule',
          rule['ruleId'],
        ])).exitCode,
        0,
      );
      final denied = await cli([
        ...send('run dart check.dart'),
        '--decision',
        'deny',
      ]);
      expect(denied.exitCode, 2);
      expect(denied.stdout, isNot(contains('jobSpawned')));
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
