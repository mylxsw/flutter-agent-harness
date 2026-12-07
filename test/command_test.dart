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
    'fallback shell validates whole pipe and file redirection operators',
    () {
      final fallback = CommandTools(
        commands.workspace,
        commands.spool,
        sandbox: SandboxVerification.detect(
          SandboxPolicy(
            commands.workspace.root,
            mode: SandboxMode.dangerFullAccess,
          ),
        ),
      );
      for (final command in [
        'echo left | cat > file',
        'echo left|cat>>file',
        if (!Platform.isWindows) 'cat < file',
      ]) {
        expect(fallback.resolveShell({'command': command})['command'], command);
      }
      for (final command in [
        'echo left || echo right',
        'echo left | | echo right',
        'echo left >>> file',
        'echo left > < file',
        'echo left >',
        '| echo right',
        'echo left |',
        'cat << file',
        'echo first\necho second',
      ]) {
        expect(
          () => fallback.resolveShell({'command': command}),
          throwsA(
            isA<ToolFailure>().having(
              (e) => e.reason,
              'reason',
              'unsupportedFallbackShellSyntax',
            ),
          ),
          reason: command,
        );
      }
    },
  );

  test(
    'command environment reaches the confined child through closed stdin',
    () async {
      final sandbox = SandboxVerification.detect(
        SandboxPolicy(commands.workspace.root),
        candidate: const _EnvironmentCheck(),
      );
      expect(sandbox.verified, isTrue);
      final confined = CommandTools(
        commands.workspace,
        commands.spool,
        sandbox: sandbox,
      );
      File('${commands.workspace.root}/environment.dart').writeAsStringSync("""
import 'dart:convert';
import 'dart:io';
Future<void> main() async {
  print(jsonEncode({
    'fixture': Platform.environment['HARNESS_CHILD_FIXTURE'],
    'emptyStdin': await stdin.isEmpty,
  }));
}
""");
      const value = "line with 'quotes' and \$\nsecond line";
      final result = await confined.run({
        'executable': 'dart',
        'args': ['environment.dart'],
        'env': {'HARNESS_CHILD_FIXTURE': value},
      }, ctx);
      expect(result['exitCode'], 0, reason: '${result['stderr']}');
      expect(jsonDecode(result['stdout']), {
        'fixture': value,
        'emptyStdin': true,
      });
    },
    skip: Platform.isMacOS ? false : 'macOS Seatbelt test',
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
      final fixturePids = File(
        '${root.path}/work/pids.txt',
      ).readAsStringSync().trim().split(' ');
      expect(fixturePids, hasLength(2));
      var ids = fixturePids;
      if (!Platform.isWindows) {
        final spawn = events.singleWhere((e) => e['type'] == 'jobSpawned');
        final group = spawn['processGroup'];
        expect(group, isNotNull);
        final table = await Process.run('/bin/ps', [
          '-A',
          '-o',
          'pid=,pgid=,stat=',
        ]);
        expect(table.exitCode, 0);
        // A PID namespace gives the fixture different IDs from the host.
        // Capture the live job and its descendants in the host process table.
        ids = [
          for (final row in LineSplitter.split(table.stdout as String))
            if (row.trim().split(RegExp(r'\s+')) case [
              final pid,
              final pgid,
              final status,
            ] when pgid == '$group' && !status.startsWith('Z'))
              pid,
        ];
        expect(ids.length, greaterThanOrEqualTo(3));
      }
      ctx.cancellation.cancel();
      final result = await run.timeout(const Duration(seconds: 10));
      expect(result['status'], 'cancelled');
      if (!Platform.isWindows) expect(result['cleanup']['remaining'], 0);
      final progress = events.firstWhere((e) => e['type'] == 'jobProgress');
      expect(progress['lastLine'], startsWith('tick '));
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

// Observe only the synthetic fixture variable before the sandbox starts.
final class _EnvironmentCheck implements SandboxBackend {
  const _EnvironmentCheck();

  @override
  String get mechanism => 'seatbelt';

  @override
  SandboxLaunch wrap(
    SandboxPolicy policy,
    String executable,
    List<String> arguments,
  ) {
    final wrapped = const SeatbeltSandbox().wrap(policy, executable, arguments);
    return (
      executable: '/bin/sh',
      arguments: [
        '-c',
        r'[ "${HARNESS_CHILD_FIXTURE+present}" != present ] || exit 76; exec "$@"',
        'harness-test-launcher',
        wrapped.executable,
        ...wrapped.arguments,
      ],
    );
  }
}
