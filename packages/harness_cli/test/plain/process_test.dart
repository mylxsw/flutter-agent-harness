@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/session.dart';
import 'package:flutter_agent_harness/sandbox.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:harness_cli/src/app/providers.dart';
import '../../tool/model_fixture.dart';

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
  tearDown(() async {
    final descriptor = File(p.join(store.directory.path, 'daemon.json'));
    if (descriptor.existsSync()) {
      final stop = await Process.run(executable, [
        'daemon',
        'stop',
        '--store',
        store.directory.path,
      ]);
      expect(stop.exitCode, 0, reason: stop.stderr.toString());
      final until = Stopwatch()..start();
      while (descriptor.existsSync() &&
          until.elapsed < const Duration(seconds: 10)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(descriptor.existsSync(), isFalse);
    }
    root.deleteSync(recursive: true);
  });

  Future<String> run(
    List<String> args,
    List<(String, String)> steps, {
    int expectedExit = 0,
    Map<String, String> environment = const {},
  }) async {
    final proc = await Process.start(
      executable,
      [...args, '--config', config.path, '--store', store.directory.path],
      environment: {
        'CLI_TEST_KEY': 'sentinel-testing-value',
        'HARNESS_LANG': 'en',
        ...environment,
      },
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

  Future<void> expectPrivateConfig() async {
    if (!Platform.isWindows) {
      expect(config.statSync().mode & 0x1ff, 0x180);
      return;
    }

    // Read the ACL on the published file using Windows' security API.
    // An inherited grant to another account would expose the key even if
    // the current user can still perform all of the CLI operations.
    const script = r"""
$ErrorActionPreference = 'Stop'
$acl = [System.IO.File]::GetAccessControl($env:HARNESS_TEST_CONFIG)
$sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$rules = $acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])
[Console]::WriteLine("protected=" + $acl.AreAccessRulesProtected)
foreach ($rule in $rules) {
  $current = $rule.IdentityReference.Value -eq $sid
  $allow = $rule.AccessControlType -eq 'Allow'
  $full = $rule.FileSystemRights -eq 'FullControl'
  [Console]::WriteLine("currentUser=$current allow=$allow fullControl=$full")
}
""";
    final encoded = base64Encode([
      for (final unit in script.codeUnits) ...[unit & 0xff, unit >> 8],
    ]);
    final acl = await Process.run(
      p.join(
        Platform.environment['SystemRoot']!,
        'System32',
        'WindowsPowerShell',
        'v1.0',
        'powershell.exe',
      ),
      ['-NoProfile', '-NonInteractive', '-EncodedCommand', encoded],
      environment: {'HARNESS_TEST_CONFIG': config.path},
    );
    expect(acl.exitCode, 0, reason: acl.stderr.toString());
    expect(LineSplitter.split(acl.stdout as String), [
      'protected=True',
      'currentUser=True allow=True fullControl=True',
    ]);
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
  test(
    'standalone CLI persists and switches private connection keys across restarts',
    () async {
      config = File(p.join(root.path, 'private config.json'));
      final fixture = await ModelFixture.start();
      addTearDown(fixture.close);
      final env = {
        'OPENAI_API_KEY': 'misleading-generic-key',
        'OPENAI_BASE_URL': fixture.url('/wrong/v1'),
        'OPENROUTER_API_KEY': 'misleading-gateway-key',
        'UNRELATED_TOKEN': 'misleading-token',
      };
      final setup = await run(
        ['init'],
        [
          ('Choose [', ':custom'),
          ('Base URL', fixture.url('/gw/v1')),
          ('Choose [1]', ''),
          ('Connection name', 'squirrel'),
          ('API key for', 'bad-fixture-key'),
          ('What next?', '1'),
          ('API key for', 'gw-key'),
          ('Number, search or model ID', ''),
        ],
        environment: env,
      );
      expect(setup, contains('HTTP 401'));
      await expectPrivateConfig();
      expect(
        setup,
        isNot(matches(r'_API_KEY|UNRELATED_TOKEN|fixture-key|gw-key')),
      );
      final use = await run(
        ['--standalone', '--workspace', work.path],
        [
          ('you> ', 'first chat'),
          ('Hello from acme/coder-large via gw', '/connect'),
          ('Base URL', fixture.url('/nolist/v1')),
          ('Choose [1]', ''),
          ('Connection name', 'corp'),
          ('API key for', 'corp-key'),
          ('Model IDs', 'corp-a'),
          ('Check this model?', '2'),
          ('Active model: corp/corp-a', 'second chat'),
          ('Hello from corp-a via nolist', '/provider squirrel'),
          ('Applies from the next message.', 'third chat'),
          ('Hello from acme/coder-large via gw', '/exit'),
        ],
        environment: env,
      );
      expect(use, contains('tool calls ✓'));
      final restart = await run(
        ['--standalone', '--workspace', work.path, '--model', 'corp/corp-a'],
        [
          ('you> ', 'after restart'),
          ('Hello from corp-a via nolist', '/config'),
          ('you> ', '/exit'),
        ],
      );
      expect(restart, contains('"authentication": "stored"'));
      final refresh = await run(['models', 'squirrel', '--refresh'], []);
      expect(refresh, contains('squirrel/acme/coder-large'));
      final routes = fixture.requests
          .map((r) => (r['path'], r['authorization']))
          .toList();
      expect(routes, [
        ('/gw/v1/models', 'Bearer bad-fixture-key'),
        ('/gw/v1/models', 'Bearer gw-key'),
        ('/gw/v1/chat/completions', 'Bearer gw-key'),
        ('/nolist/v1/models', 'Bearer corp-key'),
        ('/nolist/v1/chat/completions', 'Bearer corp-key'), // Explicit check.
        ('/nolist/v1/chat/completions', 'Bearer corp-key'),
        ('/gw/v1/chat/completions', 'Bearer gw-key'),
        ('/nolist/v1/chat/completions', 'Bearer corp-key'),
        ('/gw/v1/models', 'Bearer gw-key'),
      ]);
      final saved = jsonDecode(config.readAsStringSync());
      expect(saved['connections']['squirrel']['credential']['key'], 'gw-key');
      expect(saved['connections']['corp']['credential']['key'], 'corp-key');
      expect(
        config.readAsStringSync(),
        isNot(matches(r'misleading|bad-fixture')),
      );
      await expectPrivateConfig();
      for (final key in ['gw-key', 'corp-key', 'bad-fixture-key']) {
        expect('$setup$use$restart$refresh', isNot(contains(key)));
        for (final f
            in store.directory.listSync(recursive: true).whereType<File>()) {
          expect(f.readAsStringSync(), isNot(contains(key)), reason: f.path);
        }
      }
    },
    skip: providers.containsKey('openai') ? false : 'needs the OpenAI adapter',
  );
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
    final verified = SandboxVerification.detect(
      SandboxPolicy(
        work.resolveSymbolicLinksSync(),
        privatePaths: [config.path, store.directory.path],
      ),
    ).verified;
    final write = verified ? 'allow' : 'ask';
    final output = await run(
      [...repl(), '--tier', 'yolo'],
      [
        ('you> ', '/permissions safe'),
        ('you> ', '/tier'),
        ('you> ', '/model scripted:test'),
        ('you> ', '/tier semi_auto'),
        ('you> ', '/tier'),
        ('you> ', 'write note.txt ready'),
        if (!verified) ('approve> ', 'y'),
        ('you> ', '/exit'),
      ],
    );
    expect(output, contains('Active model:'));
    expect(
      output,
      stringContainsInOrder([
        'Usage: /permissions',
        'Tier: yolo (write: allow, exec: allow)',
        'Tier: semi_auto (write: $write, exec: ask). Applies from the next message.',
        'Tier: semi_auto (write: $write, exec: ask)\n',
      ]),
    );
    expect(File('${work.path}/note.txt').readAsStringSync(), 'ready');
    expect('approve> '.allMatches(output), hasLength(verified ? 0 : 1));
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
        [...repl(), '--standalone', '--tier', 'yolo'],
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
        [...repl(), '--standalone', '--resume'],
        [('you> ', '/resolve $call --terminate'), ('you> ', '/exit')],
      );
    });
  }
}
