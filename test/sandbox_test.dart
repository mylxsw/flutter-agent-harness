import 'dart:io';

import 'package:flutter_agent_harness/command.dart';
import 'package:flutter_agent_harness/durable.dart';
import 'package:flutter_agent_harness/policy_host.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/sandbox.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:flutter_agent_harness/workspace.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory root, work, spool;
  late Workspace workspace;

  setUp(() {
    root = Directory.systemTemp.createTempSync('harness-sandbox-test-');
    final workName = Platform.isWindows ? 'work quoted' : 'work "quoted"';
    work = Directory(p.join(root.path, workName))..createSync();
    spool = Directory(p.join(root.path, 'spool'));
    workspace = Workspace(work);
  });
  tearDown(() => root.deleteSync(recursive: true));

  test('Bubblewrap uses the same masks for a store and its sessions', () {
    final base = root.resolveSymbolicLinksSync();
    final store = Directory(p.join(base, 'store'))..createSync();
    final policyHome = Directory(p.join(store.path, 'policy'))..createSync();
    final session = Directory(p.join(store.path, 'session'))..createSync();
    final jobs = Directory(p.join(session.path, 'jobs'))..createSync();
    final journal = File(p.join(session.path, 'events.jsonl'))..createSync();
    final config = File(p.join(base, 'store-config.json'))..createSync();

    List<String> launch(Iterable<String> privatePaths) =>
        const BubblewrapSandbox('/usr/bin/bwrap')
            .wrap(
              SandboxPolicy(workspace.root, privatePaths: privatePaths),
              '/bin/sh',
              const [],
            )
            .arguments;

    final preview = launch([policyHome.path, store.path, config.path]);
    final live = launch([
      jobs.path,
      policyHome.path,
      store.path,
      session.path,
      journal.path,
      config.path,
    ]);
    expect(live, preview);
    expect(
      live,
      containsAllInOrder([
        '--tmpfs',
        store.path,
        '--remount-ro',
        store.path,
        '--ro-bind',
        '/dev/null',
        config.path,
      ]),
    );
    expect(
      live.toSet().intersection({
        policyHome.path,
        session.path,
        jobs.path,
        journal.path,
      }),
      isEmpty,
    );
  });

  test(
    'a backend that fails the write probe cannot grant shell or write trust',
    () {
      final fallback = SandboxVerification.detect(
        SandboxPolicy(workspace.root),
        candidate: const UnsandboxedFallback(),
      );
      expect(fallback.verified, isFalse);
      expect(fallback.toJson(), containsPair('reason', 'probeFailed'));
      expect(fallback.toJson(), containsPair('mechanism', 'none'));
      expect(work.listSync(), isEmpty);

      final gate = createPolicy(
        PolicyOptions(tier: 'semi_auto', sandbox: fallback),
        workspace,
        null,
        spool,
        [],
        (_) {},
      );
      Json decide(String name, Json args, {Json? rule}) =>
          gate.simulate(name, gate.tools[name]!, args, hypothetical: rule);
      expect(decide('write_file', {'path': 'note'})['verdict'], 'ask');
      const command = {'command': 'echo hello | cat > result'};
      const broadAllow = {
        'effect': 'allow',
        'scope': {'kind': 'any'},
      };
      for (final tier in ['safe', 'semi_auto', 'yolo']) {
        gate.tier = tier;
        final decision = decide('run_shell', command, rule: broadAllow);
        expect(decision['verdict'], 'ask');
        expect(decision['offers'], ['once']);
        expect(decision['deciding']['code'], 'sandboxUnavailable');
      }
      expect(
        () => gate.commands.resolveShell({'command': 'cat ../../outside'}),
        throwsA(
          isA<ToolFailure>().having(
            (e) => e.reason,
            'reason',
            'argumentEscapesWorkspace',
          ),
        ),
      );
      expect(
        () => gate.commands.resolveShell({'command': r'cat "$HOME/file"'}),
        throwsA(
          isA<ToolFailure>().having(
            (e) => e.reason,
            'reason',
            'unsupportedFallbackShellSyntax',
          ),
        ),
      );
      expect(
        () => gate.commands.resolveShell({'command': 'echo ok', 'cwd': '..'}),
        throwsA(
          isA<ToolFailure>().having(
            (e) => e.reason,
            'reason',
            'outsideWorkspace',
          ),
        ),
      );
    },
    skip: Platform.isWindows ? 'POSIX probe fixture' : false,
  );

  test(
    'Seatbelt isolates shell writes, credential reads and offline sockets',
    () async {
      final outside = File(p.join(root.path, 'outside'))
        ..writeAsStringSync('original');
      final private = File(p.join(root.path, 'private-config.json'))
        ..writeAsStringSync('fixture');
      final commands = CommandTools(
        workspace,
        spool,
        privatePaths: [private.path],
      );
      addTearDown(commands.shutdown);
      expect(commands.sandbox.toJson(), containsPair('mechanism', 'seatbelt'));
      final ctx = ToolContext(Cancellation(), (_, _) {});
      Future<Json> run(String command, {bool network = false}) =>
          commands.runShell({'command': command, 'network': network}, ctx);

      final pipeline = await run(
        'printf hello | tr a-z A-Z > result && cat result',
      );
      expect(pipeline['exitCode'], 0, reason: '${pipeline['stderr']}');
      expect(pipeline['stdout'], 'HELLO');
      expect(
        File(p.join(workspace.root, 'result')).readAsStringSync(),
        'HELLO',
      );

      for (final (command, path) in [
        ('printf changed >', outside.path),
        ('cat', private.path),
      ]) {
        final result = await run("$command '$path'");
        expect(result['exitCode'], isNot(0));
        expect(result['stderr'], contains('Operation not permitted'));
      }
      expect(outside.readAsStringSync(), 'original');
      final home = Platform.environment['HOME']!;
      if (Directory(p.join(home, '.ssh')).existsSync()) {
        final result = await run(r'ls "$HOME/.ssh" >/dev/null');
        expect(result['exitCode'], isNot(0));
        expect(result['stderr'], contains('Operation not permitted'));
      }

      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final connection = '/usr/bin/nc -z -G 1 127.0.0.1 ${server.port}';
      expect((await run(connection))['exitCode'], isNot(0));
      expect((await run(connection, network: true))['exitCode'], 0);

      final readonly = SandboxVerification.detect(
        SandboxPolicy(workspace.root, mode: SandboxMode.readOnly),
      );
      expect(readonly.verified, isTrue);
      final readOnly = CommandTools(workspace, spool, sandbox: readonly);
      final write = await readOnly.runShell({
        'command': 'touch forbidden',
      }, ctx);
      expect(write['stderr'], contains('Operation not permitted'));
      expect(File(p.join(workspace.root, 'forbidden')).existsSync(), isFalse);
    },
    skip: Platform.isMacOS ? false : 'macOS kernel test',
  );

  test('verified shell auto-approval is offline and workspace scoped', () {
    final gate = createPolicy(
      PolicyOptions(tier: 'semi_auto'),
      workspace,
      null,
      spool,
      [],
      (_) {},
    );
    expect(gate.commands.sandbox.verified, isTrue);
    Json decide(String name, Json args, {Json? rule}) =>
        gate.simulate(name, gate.tools[name]!, args, hypothetical: rule);
    expect(decide('write_file', {'path': 'note'})['verdict'], 'allow');
    expect(decide('run_shell', {'command': 'echo hi'})['verdict'], 'allow');
    for (final args in [
      {'command': 'echo hi', 'network': true},
      {'command': 'echo hi', 'cwd': root.path},
      {'command': 'echo hi', 'cwd': '..'},
    ]) {
      final result = decide(
        'run_shell',
        args,
        rule: {
          'effect': 'allow',
          'scope': {'kind': 'any'},
        },
      );
      expect(result['verdict'], 'ask');
      expect(result['deciding']['code'], 'shellElevation');
      expect(result['offers'], ['once']);
    }
    gate.tier = 'safe';
    expect(decide('run_shell', {'command': 'echo hi'})['verdict'], 'ask');
    gate.tier = 'yolo';
    expect(
      decide(
        'run_shell',
        {'command': 'echo hi'},
        rule: {
          'effect': 'deny',
          'scope': {'kind': 'any'},
        },
      )['verdict'],
      'deny',
    );
  }, skip: Platform.isMacOS ? false : 'macOS kernel test');

  test(
    'a session owns jobs across completed and paused turns and closes the process tree',
    () async {
      final store = SessionStore(Directory(p.join(root.path, 'store')));
      final session = DurableSession(store.create(work), store: store);
      addTearDown(session.close);
      final policy = PolicyOptions(tier: 'semi_auto');
      Future<TurnOutcome> call(
        String tool,
        Json args, {
        int? stallRepeat,
        bool resume = false,
      }) {
        var called = false;
        return session.submit(
          newId(),
          tool,
          (_, _) async {
            if (called) return Reply.answer('done');
            called = true;
            return Reply.call(tool, args);
          },
          (_) async => fail('unexpected approval for $tool'),
          policy: policy,
          stallRepeat: stallRepeat,
          resume: resume,
        );
      }

      Json lastResult(String tool) => session.transcript.events.lastWhere(
        (event) => event['type'] == 'toolFinished' && event['name'] == tool,
      )['result'];
      final spawned = await call('run_shell', {
        'command': 'sleep 30',
        'background': true,
      });
      final firstId = lastResult('run_shell')['jobId'];
      expect(spawned.status, 'completed');
      expect(lastResult('run_shell')['status'], 'running');

      expect(
        (await call('job_status', {'jobId': firstId})).status,
        'completed',
      );
      expect(lastResult('job_status')['status'], 'running');
      expect((await call('job_list', {})).status, 'completed');
      expect(
        (lastResult('job_list')['jobs'] as List).single['status'],
        'running',
      );
      await call('job_cancel', {'jobId': firstId});
      expect(lastResult('job_cancel')['job']['status'], 'cancelled');
      expect(session.transcript.jobs[firstId]?['runId'], spawned.turnId);

      final paused = await call('run_shell', {
        'command': 'sleep 30',
        'background': true,
      }, stallRepeat: 1);
      final pausedId = lastResult('run_shell')['jobId'];
      expect(paused.status, 'paused');
      final resumed = await call('job_cancel', {
        'jobId': pausedId,
      }, resume: true);
      expect(resumed.turnId, paused.turnId);
      expect(lastResult('job_cancel')['job']['status'], 'cancelled');
      expect(session.transcript.jobs[pausedId]?['runId'], paused.turnId);
      if (session.transcript.pause != null) await session.cancelPaused(newId());

      await call('run_shell', {'command': 'sleep 30', 'background': true});
      final secondId = lastResult('run_shell')['jobId'];
      await session.close();
      final transcript = session.transcript;
      expect(transcript.jobs[secondId]?['status'], 'sessionClosed');
      expect(transcript.jobs[secondId]?['cleanup']['remaining'], 0);
      expect(transcript.unresolved, isEmpty);
      expect(
        transcript.events.map((event) => event['sequence']),
        List.generate(transcript.events.length, (i) => i + 1),
      );
    },
    skip: Platform.isMacOS ? false : 'macOS session test',
  );
}
