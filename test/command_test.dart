import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/command.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/sandbox.dart';
import 'package:flutter_agent_harness/workspace.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  late CommandTools commands;
  late ToolContext ctx;
  final events = <Json>[];
  setUp(() {
    root = Directory.systemTemp.createTempSync();
    final work = Directory('${root.path}/work')..createSync();
    for (final f in Directory(
      'test/fixtures/phase3',
    ).listSync().whereType<File>())
      f.copySync('${work.path}/${f.uri.pathSegments.last}');
    commands = CommandTools(Workspace(work), Directory('${root.path}/spool'));
    events.clear();
    ctx = ToolContext(
      Cancellation(),
      (type, data) => events.add({'type': type, ...data}),
    );
  });
  tearDown(() async {
    await commands.shutdown();
    root.deleteSync(recursive: true);
  });
  test(
    'workspace checks reject escapes and blocked environment overrides before spawning',
    () {
      final fallback = CommandTools(
        commands.workspace,
        commands.spool,
        sandbox: SandboxVerification.detect(
          SandboxPolicy(commands.workspace.root),
          candidate: const UnsandboxedFallback(),
        ),
      );
      for (final (args, reason) in [
        ({'cwd': '..'}, 'outsideWorkspace'),
        (
          {
            'args': ['--input=/etc/hosts'],
          },
          'argumentEscapesWorkspace',
        ),
        (
          {
            'args': ['../work/check.dart'],
          },
          'argumentEscapesWorkspace',
        ),
        (
          {
            'args': [r'C:\outside'],
          },
          'argumentEscapesWorkspace',
        ),
        (
          {
            'env': {'Path': 'injected'},
          },
          'blockedEnv',
        ),
        ({'executable': '/bin/sh'}, 'invalidExecutable'),
      ]) {
        expect(
          () => fallback.resolve({'executable': 'dart', ...args}),
          throwsA(isA<ToolFailure>().having((e) => e.reason, 'reason', reason)),
        );
      }
      expect(
        commands.resolve({
          'executable': 'sudo',
          'args': ['true'],
        })['blocked'],
        true,
      );
      expect(events, isEmpty);
    },
  );
  test(
    'spooled output is addressable after truncation, including nonzero exits',
    () async {
      final result = await commands.run({
        'executable': 'dart',
        'args': ['noisy.dart'],
      }, ctx);
      expect(result['exitCode'], 3);
      expect(result['stdoutBytes'], 200000);
      expect(utf8.encode(result['stdout']).length, 16384);
      expect(result['stdoutTruncated'], true);
      final page = await commands.tools()['job_status']!.start!({
        'jobId': result['jobId'],
        'stream': 'stdout',
        'limit': 10,
      }, ctx);
      expect(page['data'], '000000000\n');
      expect(page['nextOffset'], 10);
    },
  );
  test(
    'cancellation drains both pipes and stops the fixture process tree',
    () async {
      final run = commands.run({
        'executable': 'dart',
        'args': ['slow.dart'],
      }, ctx);
      final deadline = DateTime.now().add(const Duration(seconds: 12));
      while (!events.any((e) => e['type'] == 'jobProgress') &&
          DateTime.now().isBefore(deadline))
        await Future<void>.delayed(const Duration(milliseconds: 100));
      ctx.cancellation.cancel();
      final result = await run.timeout(const Duration(seconds: 10));
      expect(result['status'], 'cancelled');
      final progress = events.firstWhere((e) => e['type'] == 'jobProgress');
      expect(progress['lastLine'], startsWith('tick '));
      final ids = File(
        '${root.path}/work/pids.txt',
      ).readAsStringSync().trim().split(' ');
      for (final id in ids) {
        final probe = Platform.isWindows
            ? await Process.run('tasklist', ['/FI', 'PID eq $id'])
            : await Process.run('ps', ['-o', 'stat=', '-p', id]);
        expect(
          Platform.isWindows
              ? probe.stdout.toString().contains(id)
              : probe.exitCode == 0 &&
                    !probe.stdout.toString().trim().startsWith('Z'),
          false,
          reason: 'PID $id still running',
        );
      }
    },
  );
}
