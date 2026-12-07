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
      final source = File(p.join(workspace.path, 'calc.dart'));
      final original = source.readAsStringSync();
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
        original.replaceFirst('a - b', 'a + b'),
      );
      expect(fix.exitCode, 0);
      Iterable<Map> events(String text) => const LineSplitter()
          .convert(text)
          .where((line) => line.startsWith('{'))
          .map((line) => jsonDecode(line) as Map);
      final isolation = events(fix.stdout).singleWhere(
        (e) => e['type'] == 'configSnapshot',
      )['command']['osIsolation'];
      expect(
        'OS-level isolation is unavailable'.allMatches(fix.stderr).length,
        isolation['available'] == true ? 0 : 1,
      );
      final steps = events(
        fix.stdout,
      ).where((e) => e['type'] == 'toolFinished').toList();
      expect(steps.map((e) => e['name']), [
        'run_command',
        'search_text',
        'read_file',
        'edit_file',
        'run_command',
      ]);
      expect(steps.first['result']['stdout'], contains('FAIL'));
      expect(steps.first['result']['exitCode'], 1);
      expect(steps.last['result']['exitCode'], 0);
      expect(steps[2]['arguments']['startLine'], 1);
      expect(steps[3]['arguments']['oldText'], 'a - b');
      final again = await cli(send('run dart check.dart'));
      expect(again.stdout, contains('exit 0: PASS'));
      expect(again.stdout, isNot(contains('approvalRequested')));
      final rule = jsonDecode((await cli(['rules', 'list', ...target])).stdout);
      expect(rule['scope']['isolation'], isolation['mechanism']);
      if (isolation['available'] == true) {
        expect(rule['scope']['sandboxMode'], isolation['mode']);
      }
      for (final context in [
        target,
        ['--id', id],
      ]) {
        final simulation = await cli([
          'policy',
          'simulate',
          ...context,
          '--tool',
          'run_command',
          '--arguments',
          '{"executable":"dart","args":["check.dart"]}',
        ]);
        expect(simulation.exitCode, 0, reason: simulation.stderr.toString());
        final decision = jsonDecode(simulation.stdout);
        expect(decision['verdict'], 'allow', reason: simulation.stdout);
        expect(decision['deciding']['ruleId'], rule['ruleId']);
      }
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
      final explained = jsonDecode(
        (await cli([
          'policy',
          'explain',
          '--id',
          id,
          '--call',
          steps.first['toolCallId'],
        ])).stdout,
      );
      expect(explained['approval']['answer'], 'workspace');
      expect(explained['outcome']['exitCode'], 1);
      final denied = await cli([
        ...send('run dart check.dart'),
        '--decision',
        'deny',
      ]);
      expect(denied.exitCode, 2);
      expect(denied.stdout, isNot(contains('jobSpawned')));
      final edit = await Process.start(Platform.resolvedExecutable, [
        'example/harness.dart',
        ...send('replace a + b with b + a'),
        '--store',
        p.join(root.path, 'store'),
      ]);
      final errors = edit.stderr.drain<void>();
      final external = "${source.readAsStringSync().trimRight()} // external\n";
      await for (final line
          in utf8.decoder.bind(edit.stdout).transform(const LineSplitter())) {
        if (line.startsWith('Approve this change?')) {
          source.writeAsStringSync(external, flush: true);
          edit.stdin.writeln('y');
          await edit.stdin.close();
        }
      }
      expect(await edit.exitCode, 4);
      await errors;
      expect(source.readAsStringSync(), external);
      final history = File(
        p.join(root.path, 'store', id, 'events.jsonl'),
      ).readAsStringSync();
      final feed = await cli(['events', '--id', id, '--after', '0']);
      expect(feed.stdout, history);
      expect((await cli(['show', '--id', id])).stdout, contains('jobFinished'));
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
