@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/session.dart';
import 'package:test/test.dart';

void main() {
  late Directory root, work;
  late File config;
  late SessionStore store;
  late Directory build;
  late String executable;
  setUpAll(() async {
    build = Directory.systemTemp.createTempSync();
    executable = '${build.path}/harness${Platform.isWindows ? '.exe' : ''}';
    final result = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'exe',
      'bin/harness.dart',
      '-o',
      executable,
    ]);
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
  });
  tearDownAll(() => build.deleteSync(recursive: true));
  setUp(() {
    root = Directory.systemTemp.createTempSync();
    work = Directory('${root.path}/work')..createSync();
    config = File('${root.path}/config.json');
    store = SessionStore(Directory('${root.path}/store'));
  });
  tearDown(() => root.deleteSync(recursive: true));

  Future<String> run(
    List<String> args,
    List<(String, String)> steps, {
    int expectedExit = 0,
  }) async {
    final proc = await Process.start(
      executable,
      [...args, '--config', config.path, '--store', store.directory.path],
      environment: {'CLI_TEST_KEY': 'sentinel-testing-value'},
    );
    addTearDown(() => proc.kill());
    final errors = proc.stderr.transform(utf8.decoder).join();
    var output = '', cursor = 0, index = 0;
    await for (final chunk in proc.stdout.transform(utf8.decoder)) {
      output += chunk;
      while (index < steps.length) {
        final (prompt, reply) = steps[index];
        final match = output.indexOf(prompt, cursor);
        if (match < 0) break;
        cursor = match + prompt.length;
        index++;
        if (reply == '<interrupt>') {
          proc.kill(ProcessSignal.sigint);
        } else {
          proc.stdin.writeln(reply);
          await proc.stdin.flush();
        }
      }
    }
    expect(await proc.exitCode, expectedExit, reason: await errors);
    expect(index, steps.length, reason: 'Missing expected CLI output: $output');
    return output;
  }

  List<String> repl() => ['--workspace', work.path, '--model', 'scripted:test'];
  test(
    'streams multiple turns, recalls history across restart and reports usage',
    () async {
      final output = await run(repl(), [
        ('you> ', 'hello'),
        ('You said: hello', 'stream 3'),
        ('chunk 1 chunk 2 chunk 3', '/exit'),
      ]);
      expect(output, contains('tokens (turn)'));
      expect(
        await run(
          [...repl(), '--resume'],
          [('you> ', 'recall hello'), ('Earlier you said: hello', '/exit')],
        ),
        contains('resumed session'),
      );
      expect(
        Session.history(
          store.list().single,
        ).where((e) => e['type'] == 'runFinished'),
        hasLength(3),
      );
    },
  );
  test('wizard stores named profile and only the key variable name', () async {
    final output = await run(
      ['init'],
      [
        ('Language', ''),
        ('Choose provider', '1'),
        ('Model', 'test-model'),
        ('API key environment variable', 'CLI_TEST_KEY'),
        ('Base URL', ''),
        ('Stream responses', ''),
        ('Default permission tier', ''),
        ('Profile name', 'demo'),
        ('default profile', ''),
      ],
    );
    expect(output, isNot(contains('sentinel-testing-value')));
    final json = jsonDecode(config.readAsStringSync());
    expect(json['profiles']['demo']['apiKeyEnv'], 'CLI_TEST_KEY');
    expect(json['defaultProfile'], 'demo');
  });
  test(
    'inline approval creates reusable rule, inline question consumes only its answer',
    () async {
      final file = File('${work.path}/note.txt')..writeAsStringSync('draft\n');
      final output = await run(repl(), [
        ('you> ', 'edit note.txt draft ready'),
        ('approve> ', 'a'),
        ('you> ', 'edit note.txt ready done'),
        ('you> ', 'ask Color? | blue, red'),
        ('answer> ', '2'),
        ('you> ', '/rules'),
        ('you> ', '/exit'),
      ]);
      expect(file.readAsStringSync(), 'done\n');
      expect('approve> '.allMatches(output), hasLength(1));
      expect(output, contains('You chose red'));
    },
  );
  test('switches model and tier for subsequent turns', () async {
    final output = await run(repl(), [
      ('you> ', '/model scripted:test'),
      ('you> ', '/tier semi_auto'),
      ('you> ', 'write note.txt ready'),
      ('you> ', '/exit'),
    ]);
    expect(output, contains('Active model:'));
    expect(File('${work.path}/note.txt').readAsStringSync(), 'ready');
    expect(output, isNot(contains('approve> ')));
  });
  if (!Platform.isWindows)
    test('interrupt cancels streaming and preserves the session', () async {
      final output = await run(repl(), [
        ('you> ', 'stream 1000 slow'),
        ('chunk 3', '<interrupt>'),
        ('Turn cancelled.', 'hello'),
        ('You said: hello', '/exit'),
      ]);
      expect(output, isNot(contains('chunk 1000')));
      expect(
        Session.history(
          store.list().single,
        ).where((e) => e['type'] == 'runFinished').map((e) => e['status']),
        ['cancelled', 'completed'],
      );
    });
  if (!Platform.isWindows) {
    test(
      'interrupt terminates the active command group before returning to idle',
      () async {
        await run(
          [...repl(), '--tier', 'yolo'],
          [
            ('you> ', 'run sleep 30'),
            (r'$ sleep 30', '<interrupt>'),
            ('you> ', '/exit'),
          ],
        );
        final rows = Session.history(store.list().single);
        final end = rows.singleWhere((r) => r['type'] == 'jobFinished');
        expect(end['cleanup']['remaining'], 0);
        expect(end['status'], 'cancelled');
        final pid = rows.singleWhere((r) => r['type'] == 'jobSpawned')['pid'];
        expect((await Process.run('kill', ['-0', '$pid'])).exitCode, isNot(0));
      },
    );
    test('second interrupt exits 130 and the journal reopens', () async {
      await run(
        [...repl(), '--tier', 'yolo'],
        [
          ('you> ', 'run sleep 30'),
          (r'$ sleep 30', '<interrupt>'),
          ('Cancelling ...', '<interrupt>'),
        ],
        expectedExit: 130,
      );
      final rows = Session.history(store.list().single).toList();
      expect(
        rows.where(
          (r) => r['type'] == 'runFinished' && r['status'] == 'completed',
        ),
        isEmpty,
      );
      final call = rows.lastWhere(
        (r) => r['type'] == 'toolStarted',
      )['toolCallId'];
      await run(
        [...repl(), '--resume'],
        [('you> ', '/resolve $call --terminate'), ('you> ', '/exit')],
      );
    });
  }
}
