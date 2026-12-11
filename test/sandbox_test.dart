import 'dart:io';

import 'package:flutter_agent_harness/command.dart';
import 'package:flutter_agent_harness/durable.dart';
import 'package:flutter_agent_harness/policy_host.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/rules.dart';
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
    'permission decisions and saved scopes are independent of the sandbox',
    () {
      final sandboxStates = [
        SandboxVerification.detect(
          SandboxPolicy(workspace.root, enabled: false),
        ),
        SandboxVerification.detect(
          SandboxPolicy(workspace.root),
          candidate: const UnsandboxedFallback(),
        ),
        SandboxVerification.detect(SandboxPolicy(workspace.root)),
      ];
      expect(sandboxStates[0].failure, 'disabled');
      expect(sandboxStates[1].failure, 'probeFailed');
      expect(sandboxStates[1].toJson()['warning'], sandboxUnavailableNotice);
      const command = {'command': r'printf "%s" hello | cat', 'network': true};
      for (final (mode, write, shell) in [
        ('default', 'ask', 'ask'),
        ('acceptEdits', 'allow', 'ask'),
        ('plan', 'deny', 'deny'),
        ('bypassPermissions', 'allow', 'allow'),
      ]) {
        final decisions = <Json>[];
        for (final sandbox in sandboxStates) {
          final gate = createPolicy(
            PolicyOptions(permissionMode: mode, sandbox: sandbox),
            workspace,
            null,
            spool,
            [],
            (_) {},
          );
          Json decide(String tool, Json args, {Json? rule}) =>
              gate.simulate(tool, gate.tools[tool]!, args, hypothetical: rule);
          expect(decide('read_file', {'path': 'note'})['verdict'], 'allow');
          expect(decide('write_file', {'path': 'note'})['verdict'], write);
          final shellDecision = decide('run_shell', command);
          expect(shellDecision['verdict'], shell);
          expect(
            decide(
              'run_shell',
              command,
              rule: {
                'effect': 'deny',
                'tool': 'run_shell',
                'scope': {'kind': 'any'},
              },
            )['verdict'],
            'deny',
          );
          decisions.add({
            for (final key in ['fingerprint', 'offers', 'offeredScope'])
              key: shellDecision[key],
          });
        }
        expect(decisions, everyElement(decisions.first));
      }
    },
    skip: Platform.isWindows ? 'POSIX probe fixture' : false,
  );

  test('shell approval can be saved for a session or workspace', () {
    final home = Directory(p.join(root.path, 'policy'));
    final history = <Json>[];
    final gate = createPolicy(
      PolicyOptions(policyHome: home),
      workspace,
      null,
      spool,
      history,
      history.add,
    );
    Json decide(Json args) =>
        gate.decision('run_shell', gate.tools['run_shell']!, args);
    const first = {'command': 'printf first'};
    final proposal = decide(first);
    expect(proposal['offers'], ['once', 'session', 'workspace']);
    gate.persist('session', 'run_shell', proposal, {'sessionId': 'session'});
    expect(decide(first)['verdict'], 'allow');
    expect(decide({...first, 'network': true})['verdict'], 'ask');
    const second = {'command': 'printf second'};
    gate.persist('workspace', 'run_shell', decide(second), {
      'sessionId': 'session',
    });
    final reopened = createPolicy(
      PolicyOptions(policyHome: home),
      workspace,
      null,
      spool,
      [],
      (_) {},
    );
    expect(
      reopened.decision(
        'run_shell',
        reopened.tools['run_shell']!,
        first,
      )['verdict'],
      'ask',
    );
    expect(
      reopened.decision(
        'run_shell',
        reopened.tools['run_shell']!,
        second,
      )['verdict'],
      'allow',
    );
    RuleStore(home, workspace.root).add({
      'effect': 'deny',
      'tool': 'run_shell',
      'scope': {'kind': 'any'},
    }, 'deny-shell');
    gate.permissionMode = 'bypassPermissions';
    expect(decide(second)['verdict'], 'deny');
  });

  test(
    'Seatbelt allows host reads and temp writes and limits outside writes and network',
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
      final ssh = Directory(p.join(root.path, '.ssh'))..createSync();
      final fixture = File(p.join(ssh.path, 'fixture'))
        ..writeAsStringSync('harmless fixture');
      expect(
        (await run("cat '${fixture.path}'"))['stdout'],
        'harmless fixture',
      );
      final scratch = await run(
        r'printf temporary > "$TMPDIR/test" && cat "$TMPDIR/test"',
      );
      expect(scratch['exitCode'], 0, reason: '${scratch['stderr']}');
      expect(scratch['stdout'], 'temporary');

      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final connection = '/usr/bin/nc -z -G 1 127.0.0.1 ${server.port}';
      expect((await run(connection))['exitCode'], isNot(0));
      expect((await run(connection, network: true))['exitCode'], 0);

      // A blanket mach-lookup deny takes out LaunchServices along with the
      // network brokers, and every GUI process then dies at startup. Compare
      // against an unsandboxed run so a host without a window server does not
      // turn this into a false failure.
      final host = await Process.run('/usr/bin/lsappinfo', const ['list']);
      if ((host.stdout as String).trim().isNotEmpty) {
        final sandboxed = await run('/usr/bin/lsappinfo list');
        expect(sandboxed['exitCode'], 0, reason: '${sandboxed['stderr']}');
        expect((sandboxed['stdout'] as String).trim(), isNotEmpty);
      }
    },
    skip: Platform.isMacOS ? false : 'macOS kernel test',
  );

  test(
    'Seatbelt scopes Unix sockets to writable roots and keeps TCP closed',
    () async {
      final commands = CommandTools(workspace, spool);
      addTearDown(commands.shutdown);
      final ctx = ToolContext(Cancellation(), (_, _) {});
      Future<Json> run(String command) =>
          commands.runShell({'command': command}, ctx);

      // A process may bind and reach a socket in its private temp directory.
      final local = await run(r'''
sock="$TMPDIR/local.sock"
/usr/bin/nc -lU "$sock" >/dev/null 2>&1 & server=$!
i=0; while [ ! -S "$sock" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i+1)); done
printf hi | /usr/bin/nc -w1 -U "$sock"; rc=$?
kill $server 2>/dev/null
exit $rc
''');
      expect(local['exitCode'], 0, reason: '${local['stderr']}');

      // The per-user temp directory, which macOS derives without $TMPDIR,
      // accepts new entries so browsers can create their socket directory,
      // but existing files there stay protected.
      final probe = p.join(Directory.systemTemp.path, 'harness-probe-$pid');
      addTearDown(() {
        final dir = Directory(probe);
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      expect((await run('mkdir $probe'))['exitCode'], 0);
      final existing = File('$probe/outside')..writeAsStringSync('original');
      final write = await run('printf x > ${existing.path}');
      expect(write['exitCode'], isNot(0));
      expect(write['stderr'], contains('Operation not permitted'));
      expect(existing.readAsStringSync(), 'original');

      // A socket outside those roots stays unreachable even when it exists.
      final outside = Directory('/private/tmp/harness-socket-$pid')
        ..createSync(recursive: true);
      addTearDown(() {
        if (outside.existsSync()) outside.deleteSync(recursive: true);
      });
      final path = p.join(outside.path, 'outside.sock');
      final listener = await Process.start('/usr/bin/nc', ['-lU', path]);
      addTearDown(listener.kill);
      for (var i = 0; i < 100; i++) {
        if (FileSystemEntity.typeSync(path) != FileSystemEntityType.notFound) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final denied = await run('printf hi | /usr/bin/nc -w1 -U $path');
      expect(denied['exitCode'], isNot(0));
    },
    skip: Platform.isMacOS ? false : 'macOS kernel test',
  );

  test(
    'a session owns jobs across completed and paused turns and closes the process tree',
    () async {
      final store = SessionStore(Directory(p.join(root.path, 'store')));
      final session = DurableSession(store.create(work), store: store);
      addTearDown(session.close);
      final policy = PolicyOptions(permissionMode: 'bypassPermissions');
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
