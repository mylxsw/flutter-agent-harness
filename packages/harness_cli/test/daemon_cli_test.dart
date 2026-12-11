@Timeout(Duration(minutes: 2))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/inputs.dart';
import 'package:flutter_agent_harness/rules.dart';
import 'package:flutter_agent_harness/runtime.dart' show Json, newId;
import 'package:flutter_agent_harness/sandbox.dart'
    show sandboxUnavailableNotice;
import 'package:flutter_agent_harness/session.dart';
import 'package:harness_cli/src/daemon/transport.dart';
import 'package:harness_cli/src/version.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  const idleEnvironment = {'HARNESS_DAEMON_IDLE_SECONDS': '1'};
  late Directory root, workspace, store;
  late String binary, config;
  Directory? build;

  setUpAll(() async {
    final compiled = Platform.environment['HARNESS_ACCEPTANCE_BINARY'];
    if (compiled != null) {
      binary = compiled;
      return;
    }
    build = Directory.systemTemp.createTempSync('harness-daemon-build-');
    binary = p.join(
      build!.path,
      Platform.isWindows ? 'harness.exe' : 'harness',
    );
    final compile = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'exe',
      'bin/harness.dart',
      '-o',
      binary,
    ]);
    expect(compile.exitCode, 0, reason: '${compile.stdout}\n${compile.stderr}');
  });
  tearDownAll(() => build?.deleteSync(recursive: true));
  setUp(() {
    root = Directory.systemTemp.createTempSync('harness-daemon-test-');
    workspace = Directory(p.join(root.path, 'project'))..createSync();
    store = Directory(p.join(root.path, 'sessions'));
    config = p.join(root.path, 'config.json');
  });
  tearDown(() async {
    final endpoint = DaemonEndpoint(store.path);
    if (endpoint.file('daemon.json').existsSync()) {
      final connection = await endpoint.ensureRunning(start: false);
      try {
        await connection.call('daemon.stop');
      } finally {
        connection.close();
      }
      await _until(() => !endpoint.file('daemon.json').existsSync());
    }
    root.deleteSync(recursive: true);
  });

  List<String> options() => [
    '--workspace',
    workspace.path,
    '--store',
    store.path,
    '--config',
    config,
    '--model',
    'scripted:test',
  ];
  Future<_Cli> start([
    List<String> args = const [],
    Map<String, String> environment = const {},
  ]) async {
    final cli = _Cli(
      await Process.start(
        binary,
        ['--plain', ...options(), ...args],
        environment: {'HARNESS_LANG': 'en', ...environment},
      ),
    );
    addTearDown(cli.close);
    return cli;
  }

  test(
    'daemon keeps attached sessions and exits after they disconnect',
    () async {
      final cli = await start([], idleEnvironment);
      await cli.send('before idle shutdown');
      await cli.waitFor('You said: before idle shutdown');
      final session = SessionStore(store).list().single;
      final endpoint = DaemonEndpoint(store.path);
      final pidFile = endpoint.file('daemon.pid');
      final pid = pidFile.readAsStringSync();

      await Future<void>.delayed(const Duration(seconds: 4));
      expect(pidFile.readAsStringSync(), pid);
      await cli.exit();
      await _until(() => !endpoint.file('daemon.token').existsSync());
      expect(endpoint.file('daemon.json').existsSync(), isFalse);
      expect(pidFile.existsSync(), isFalse);

      final restarted = await Process.run(binary, [
        'exec',
        ...options(),
        '--session',
        p.basename(session.path),
        'after restart',
      ], environment: idleEnvironment);
      expect(restarted.exitCode, 0, reason: restarted.stderr.toString());
      expect(restarted.stdout, contains('You said: after restart'));
      expect(SessionStore(store).list().single.path, session.path);
      expect(pidFile.readAsStringSync(), isNot(pid));
      await _until(() => !endpoint.file('daemon.token').existsSync());
    },
  );

  test('daemon exits only after a detached shell job finishes', () async {
    final cli = await start([
      '--no-sandbox',
      '--permission-mode',
      'bypassPermissions',
    ], idleEnvironment);
    await cli.send('shell-bg while [ ! -f finish ]; do sleep 0.1; done');
    late Directory session;
    await _until(() {
      final current = SessionStore(store).list().singleOrNull;
      if (current == null ||
          !Session.history(
            current,
          ).any((row) => row['type'] == 'runFinished')) {
        return false;
      }
      session = current;
      return true;
    });
    expect(
      Session.history(session).any((row) => row['type'] == 'jobSpawned'),
      isTrue,
    );
    await cli.exit();

    final endpoint = DaemonEndpoint(store.path);
    await Future<void>.delayed(const Duration(seconds: 4));
    expect(endpoint.file('daemon.json').existsSync(), isTrue);
    expect(
      Session.history(session).any((row) => row['type'] == 'jobFinished'),
      isFalse,
    );
    File(p.join(workspace.path, 'finish')).createSync();
    await _until(() => !endpoint.file('daemon.token').existsSync());
    expect(
      Session.history(session),
      contains(
        allOf(
          containsPair('type', 'jobFinished'),
          containsPair('status', 'exited'),
        ),
      ),
    );
  }, skip: Platform.isWindows);

  test('daemon exits after the last scheduled occurrence', () async {
    final added = await Process.run(binary, [
      'schedule',
      'add',
      ...options(),
      '--every',
      '5',
      '--max-runs',
      '1',
      'scheduled before shutdown',
    ], environment: idleEnvironment);
    expect(added.exitCode, 0, reason: added.stderr.toString());
    final endpoint = DaemonEndpoint(store.path);
    await _until(() => !endpoint.file('daemon.token').existsSync());
    final session = SessionStore(store).list().single;
    expect(
      Session.history(session).lastWhere((row) => row['type'] == 'runFinished'),
      containsPair('answer', 'You said: scheduled before shutdown'),
    );
  }, skip: Platform.isWindows);

  test(
    'RPC permission modes and sandbox override use the same policy',
    () async {
      final bootstrap = await Process.run(binary, [
        'exec',
        ...options(),
        'bootstrap',
      ]);
      expect(bootstrap.exitCode, 0, reason: bootstrap.stderr.toString());
      final client = await DaemonEndpoint(
        store.path,
      ).ensureRunning(start: false);
      addTearDown(client.close);
      final session = SessionStore(store).create(workspace);
      final params = {
        'sessionId': p.basename(session.path),
        'cwd': workspace.path,
        'config': config,
        'model': 'scripted:test',
        'images': <String>[],
        'resume': false,
      };
      Future<dynamic> turn(String mode, String text, Object enabled) =>
          client.call('session.turn', {
            ...params,
            'requestId': newId(),
            'text': text,
            'permissionMode': mode,
            'sandboxEnabled': enabled,
          });

      for (final invalid in ['safe', 'semi_auto', 'yolo', 'Plan']) {
        await expectLater(
          turn(invalid, 'hello', false),
          throwsA(isA<DaemonError>()),
        );
      }
      await expectLater(
        turn('default', 'hello', 'false'),
        throwsA(isA<DaemonError>()),
      );

      await turn('plan', 'write blocked.txt no', false);
      expect(File(p.join(workspace.path, 'blocked.txt')).existsSync(), isFalse);
      for (final enabled in [false, true]) {
        await turn('acceptEdits', 'write note-$enabled.txt ready', enabled);
        expect(
          File(p.join(workspace.path, 'note-$enabled.txt')).readAsStringSync(),
          'ready',
        );
      }
      if (!Platform.isWindows) {
        await turn('bypassPermissions', 'shell printf rpc-shell', false);
        expect(
          Session.history(session).any(
            (e) =>
                e['type'] == 'toolFinished' &&
                e['result']?['stdout'] == 'rpc-shell',
          ),
          isTrue,
        );
      }
      RuleStore(
        Directory(p.join(store.path, 'policy')),
        workspace.resolveSymbolicLinksSync(),
      ).add({
        'effect': 'deny',
        'tool': 'write_file',
        'scope': {'kind': 'path', 'path': 'deny.txt', 'match': 'exact'},
      }, newId());
      await turn('bypassPermissions', 'write deny.txt forbidden', true);
      expect(File(p.join(workspace.path, 'deny.txt')).existsSync(), isFalse);
      final rows = Session.history(session);
      expect(rows.where((e) => e['type'] == 'approvalRequested'), isEmpty);
      expect(
        rows
            .where((e) => e['type'] == 'policyEvaluated')
            .map((e) => e['deciding']['code']),
        containsAll(['planMode', 'ruleDeny']),
      );
      expect(
        rows
            .where((e) => e['type'] == 'configSnapshot')
            .map((e) => e['command']['osIsolation']['enabled']),
        containsAll([false, true]),
      );
    },
  );

  test(
    'RPC exec.run rejects invalid flags before creating a session',
    () async {
      final endpoint = DaemonEndpoint(store.path);
      final daemon = await Process.start(binary, [
        'daemon',
        'serve',
        '--store',
        store.path,
      ]);
      final errors = daemon.stderr.transform(utf8.decoder).join();
      final output = daemon.stdout.drain<void>();
      DaemonConnection? connection;
      try {
        await _until(() => endpoint.file('daemon.json').existsSync());
        final client = connection = await endpoint.ensureRunning(start: false);
        final sessions = SessionStore(store);
        final edit = File(p.join(workspace.path, 'rpc-exec.txt'));
        final execId = newId();
        Future<dynamic> run(String id, Object flags) =>
            client.call('exec.run', {
              'execId': id,
              'cwd': workspace.path,
              'flags': flags,
              'words': ['write rpc-exec.txt accepted'],
              'images': <String>[],
            });
        final flags = {
          '--config': config,
          '--store': store.path,
          '--workspace': workspace.path,
          '--model': 'scripted:test',
          '--permission-mode': 'acceptEdits',
          '--max-turns': '3',
          '--json': 'true',
        };
        for (final invalid in [
          {...flags, '--tier': 'safe'},
          {...flags, '--sandbox': 'read_only'},
          {...flags, '--no-sandbox': 'false'},
          {...flags, '--sandbox': true},
          {...flags, '--json': ''},
          {...flags, '--sandbox': 'true', '--no-sandbox': 'true'},
          for (final mode in ['safe', 'semi_auto', 'yolo', 'Plan'])
            {...flags, '--permission-mode': mode},
          <String>[],
        ]) {
          await expectLater(
            run(execId, invalid),
            throwsA(isA<DaemonError>().having((e) => e.code, 'code', -32602)),
          );
          expect(sessions.list(), isEmpty);
          expect(edit.existsSync(), isFalse);
        }

        expect(
          await run(execId, {...flags, '--sandbox': 'true'}),
          containsPair('code', 0),
        );
        expect(edit.readAsStringSync(), 'accepted');
        expect(
          await run(newId(), {
            ...flags,
            '--permission-mode': 'plan',
            '--no-sandbox': 'true',
            '--continue': 'true',
          }),
          containsPair('code', 2),
        );
        final history = Session.history(sessions.list().single);
        final snapshots = history.where((e) => e['type'] == 'configSnapshot');
        expect(snapshots.map((e) => e['policy']['permissionMode']), [
          'acceptEdits',
          'plan',
        ]);
        expect(snapshots.map((e) => e['command']['osIsolation']['enabled']), [
          true,
          false,
        ]);
      } finally {
        if (connection == null) {
          daemon.kill();
        } else {
          try {
            await connection.call('daemon.stop');
          } finally {
            connection.close();
          }
        }
        final code = await daemon.exitCode.timeout(const Duration(seconds: 10));
        await output;
        if (connection != null) expect(code, 0, reason: await errors);
      }
    },
  );

  for (final (choice, lifetime) in [('s', 'session'), ('a', 'workspace')]) {
    test('plain shell approval shows and retains the $lifetime scope', () async {
      final cli = await start(['--no-sandbox']);
      const command = 'printf "%s" \'shell scope\'';
      const scope = {
        'kind': 'shell',
        'command': command,
        'cwd': '.',
        'network': false,
      };
      final preview =
          'exact shell command ${jsonEncode(command)}, cwd ".", network false';
      await cli.waitFor('you> ');
      await cli.send('shell $command');
      await cli.waitFor('approve> ');
      expect(
        cli.output.toString(),
        contains('[s] session  allow $preview for this session'),
      );
      expect(
        cli.output.toString(),
        contains(
          '[a] always   allow $preview in ${workspace.resolveSymbolicLinksSync()} until revoked',
        ),
      );
      await cli.send(choice);
      await cli.waitFor('you> ', occurrences: 2);
      await cli.send('/sandbox');
      await cli.waitFor('you> ', occurrences: 3);
      await cli.send('shell $command');
      await cli.waitFor('you> ', occurrences: 4);
      await cli.exit();

      final history = Session.history(SessionStore(store).list().single);
      final approval = history.singleWhere(
        (e) => e['type'] == 'approvalRequested',
      );
      final saved = lifetime == 'session'
          ? history.singleWhere((e) => e['type'] == 'grantRecorded')
          : RuleStore(
              Directory(p.join(store.path, 'policy')),
              workspace.resolveSymbolicLinksSync(),
            ).list().single;
      expect(approval['offeredScope'], scope);
      expect(saved['scope'], scope);
      expect(
        history
            .where((e) => e['type'] == 'toolFinished')
            .map((e) => e['result']['stdout']),
        ['shell scope', 'shell scope'],
      );
      expect(
        history
            .where((e) => e['type'] == 'configSnapshot')
            .map((e) => e['command']['osIsolation']['enabled']),
        [false, true],
      );
    }, skip: Platform.isWindows ? 'Requires POSIX shell' : false);
  }

  test(
    'daemon plain reports sandbox fallback only at startup and re-enable',
    () async {
      final makeReadOnly = await Process.run('chmod', ['u-w', workspace.path]);
      expect(makeReadOnly.exitCode, 0, reason: makeReadOnly.stderr.toString());
      try {
        final cli = await start(['--sandbox']);
        int notices() =>
            sandboxUnavailableNotice.allMatches(cli.output.toString()).length;
        await cli.waitFor('you> ');
        expect(notices(), 1);
        for (final count in [2, 3]) {
          await cli.send('hello $count');
          await cli.waitFor('you> ', occurrences: count);
          expect(notices(), 1);
        }
        await cli.send('/sandbox');
        await cli.waitFor('OS sandbox: disabled');
        await cli.waitFor('you> ', occurrences: 4);
        expect(notices(), 1);
        await cli.send('/sandbox');
        await cli.waitFor('you> ', occurrences: 5);
        expect(notices(), 2);
        await cli.send('after re-enable');
        await cli.waitFor('you> ', occurrences: 6);
        await cli.exit();
        expect(notices(), 2);
        expect(cli.output.toString(), contains('You said: after re-enable'));
      } finally {
        final restore = await Process.run('chmod', ['u+w', workspace.path]);
        expect(restore.exitCode, 0, reason: restore.stderr.toString());
      }
    },
    skip: Platform.isMacOS ? false : 'Requires the macOS sandbox probe',
  );

  test(
    'daemon plain reports a failed sandbox probe between turns once',
    () async {
      final cli = await start([
        '--sandbox',
        '--permission-mode',
        'bypassPermissions',
      ]);
      int prompts = 1;
      await cli.waitFor('you> ');
      int notices() =>
          sandboxUnavailableNotice.allMatches(cli.output.toString()).length;
      Future<String> command(String input) async {
        final start = cli.output.length;
        await cli.send(input);
        await cli.waitFor('you> ', occurrences: ++prompts);
        return cli.output.toString().substring(start);
      }

      await command('first turn');
      expect(await command('/status'), contains('OS sandbox: seatbelt'));
      expect(notices(), 0);
      final session = SessionStore(store).list().single;
      final makeReadOnly = await Process.run('chmod', ['u-w', workspace.path]);
      expect(makeReadOnly.exitCode, 0, reason: makeReadOnly.stderr.toString());
      try {
        expect(
          await command('second turn'),
          contains(sandboxUnavailableNotice),
        );
        final status = await command('/status');
        expect(status, contains('OS sandbox: unavailable'));
        expect(status, isNot(contains('OS sandbox: seatbelt')));
        expect(
          await command('shell printf fallback-shell'),
          contains('fallback-shell'),
        );
        expect(await command('/status'), contains('OS sandbox: unavailable'));
        expect(notices(), 1);

        // An attachment made after the replay window was cleared sees the
        // daemon's latest state even with a different local startup setting.
        final follower = await start([
          '--no-sandbox',
          '--session',
          p.basename(session.path),
        ]);
        await follower.waitFor('you> ');
        expect(follower.output.toString(), contains(sandboxUnavailableNotice));
        await follower.send('/status');
        await follower.waitFor('you> ', occurrences: 2);
        expect(follower.output.toString(), contains('OS sandbox: unavailable'));
        final toggleStart = follower.output.length;
        await follower.send('/sandbox');
        await follower.waitFor('you> ', occurrences: 3);
        expect(
          follower.output.toString().substring(toggleStart),
          contains('OS sandbox: disabled'),
        );
        await follower.exit();
      } finally {
        final restore = await Process.run('chmod', ['u+w', workspace.path]);
        expect(restore.exitCode, 0, reason: restore.stderr.toString());
      }

      await command('seatbelt restored');
      expect(await command('/status'), contains('OS sandbox: seatbelt'));
      expect(notices(), 1);
      await cli.exit();
      expect(SessionStore(store).list().map((d) => d.path), [session.path]);
      final history = Session.history(session);
      final isolation = history
          .where((e) => e['type'] == 'configSnapshot')
          .map((e) => e['command']['osIsolation'] as Json)
          .toList();
      expect(isolation.map((e) => e['mechanism']), [
        'seatbelt',
        'none',
        'none',
        'seatbelt',
      ]);
      expect(isolation.map((e) => e['enabled']), everyElement(isTrue));
      expect(isolation.map((e) => e['available']), [true, false, false, true]);
      expect(isolation[1]['reason'], 'probeFailed');
      expect(history.where((e) => e['type'] == 'approvalRequested'), isEmpty);
      expect(
        history.singleWhere(
          (e) => e['type'] == 'toolFinished',
        )['result']['stdout'],
        'fallback-shell',
      );
    },
    skip: Platform.isMacOS ? false : 'Requires the macOS sandbox probe',
  );

  test(
    'authenticated schedule.add rejects execution flags before persistence',
    () async {
      store = Directory(p.join(workspace.path, 'sessions'));
      final bootstrap = await Process.run(binary, [
        'exec',
        ...options(),
        'bootstrap',
      ]);
      expect(bootstrap.exitCode, 0, reason: bootstrap.stderr.toString());
      final client = await DaemonEndpoint(
        store.path,
      ).ensureRunning(start: false);
      addTearDown(client.close);
      final schedule = {
        'workspace': workspace.path,
        'config': config,
        'model': 'scripted:test',
        'prompt': 'scheduled hello',
        'everySeconds': 3600,
        'maxRuns': 1,
      };
      final directory = Directory(p.join(store.path, 'schedules'));
      for (final flags in [
        {'--budget-usd': '0', '--max-turns': '0'},
        {'--budget-usd': '1'},
        {'--max-turns': '2'},
        {'--sandbox': 'workspace_write'},
        'not a flags map',
      ]) {
        await expectLater(
          client.call('schedule.add', {...schedule, 'flags': flags}),
          throwsA(
            isA<DaemonError>().having((error) => error.code, 'code', -32602),
          ),
        );
        expect(directory.existsSync(), isFalse);
      }
      expect(await client.call('schedule.list'), isEmpty);

      final added = await client.call('schedule.add', {
        ...schedule,
        'flags': {},
      });
      expect(added, containsPair('maxRuns', 1));
      expect(await client.call('schedule.list'), [added]);
    },
    skip: Platform.isWindows,
  );

  test(
    'two attached compiled CLIs decide one approval and execute one write',
    () async {
      final origin = await start();
      await origin.waitFor('you> ');
      await origin.send('write result.txt approved');
      await origin.waitFor('approve> ');

      final session = SessionStore(store).list().single;
      final follower = await start(['--session', p.basename(session.path)]);
      await follower.waitFor('approve> ');
      final endpoint = DaemonEndpoint(store.path);
      final client = await endpoint.ensureRunning(start: false);
      addTearDown(client.close);
      expect(
        endpoint.file('daemon.pid').readAsStringSync().trim(),
        matches(r'^\d+$'),
      );
      final descriptor =
          jsonDecode(endpoint.file('daemon.json').readAsStringSync()) as Map;
      expect(descriptor.containsKey('token'), isFalse);
      if (!Platform.isWindows) {
        final socket = await FileStat.stat(descriptor['socket'] as String);
        expect(socket.mode & 0x1ff, 0x180);
        expect(endpoint.file('daemon.token').statSync().mode & 0x1ff, 0x180);
      } else {
        expect(descriptor['port'], isA<int>());
      }

      await Future.wait([origin.send('y'), follower.send('y')]);
      await origin.waitFor('Wrote result.txt');
      await follower.waitFor('Wrote result.txt');
      await Future.wait([origin.exit(), follower.exit()]);
      expect(
        File(p.join(workspace.path, 'result.txt')).readAsStringSync(),
        'approved',
      );
      final rows = Session.history(session).toList();
      expect(
        rows.where((row) => row['type'] == 'approvalDecided'),
        hasLength(1),
      );
      expect(
        rows.where(
          (row) => row['type'] == 'toolStarted' && row['name'] == 'write_file',
        ),
        hasLength(1),
      );

      final ticket = rows.singleWhere(
        (row) => row['type'] == 'approvalRequested',
      );
      final params = {
        'sessionId': p.basename(session.path),
        'approvalId': ticket['approvalId'],
        'payloadDigest': ticket['payloadDigest'],
        'origin': ticket['origin'],
        'grant': 'once',
      };
      expect(await client.call('approval.submit', params), {
        'receipt': 'duplicate',
      });
      expect(
        await client.call('approval.submit', {...params, 'grant': 'deny'}),
        {'receipt': 'conflict'},
      );
    },
  );

  test(
    'an attached terminal can close and a new terminal can answer the same ticket',
    () async {
      final origin = await start();
      await origin.waitFor('you> ');
      await origin.send('write reconnected.txt resumed');
      await origin.waitFor('approve> ');
      final session = SessionStore(store).list().single;
      final id = p.basename(session.path);
      final initial = Session.history(
        session,
      ).singleWhere((row) => row['type'] == 'approvalRequested');

      origin.process.kill(
        Platform.isWindows ? ProcessSignal.sigkill : ProcessSignal.sigterm,
      );
      await origin.process.exitCode.timeout(const Duration(seconds: 10));
      final follower = await start(['--session', id]);
      await follower.waitFor('approve> ');
      await follower.send('y');
      await follower.waitFor('Wrote reconnected.txt');
      await follower.exit();

      final rows = Session.history(session).toList();
      expect(rows.where((row) => row['type'] == 'runStarted'), hasLength(1));
      expect(
        rows.singleWhere(
          (row) => row['type'] == 'approvalDecided',
        )['approvalId'],
        initial['approvalId'],
      );
      expect(
        File(p.join(workspace.path, 'reconnected.txt')).readAsStringSync(),
        'resumed',
      );
    },
  );

  test('Ctrl+C stops a queued follow-up on the compiled daemon CLI', () async {
    final cli = await start();
    await cli.waitFor('you> ');
    await cli.send('write queued.txt approved');
    await cli.waitFor('approve> ');

    final session = SessionStore(store).list().single;
    final original = Session.history(
      session,
    ).singleWhere((row) => row['type'] == 'runStarted');
    final requestId = newId();
    await InputInbox(session).send({
      'kind': 'queue',
      'requestId': requestId,
      'text': 'stream 120 slow',
    });
    await cli.send('y');
    await cli.waitFor('chunk 3 ');

    final endpoint = DaemonEndpoint(store.path);
    final client = await endpoint.ensureRunning(start: false);
    addTearDown(client.close);
    final stale = await client.call('session.cancel', {
      'sessionId': p.basename(session.path),
      'requestId': original['requestId'],
    });
    final followUp = Session.history(session).singleWhere(
      (row) => row['type'] == 'runStarted' && row['requestId'] == requestId,
    );
    Json? finish(Object? runId) => Session.history(session)
        .where((row) => row['type'] == 'runFinished' && row['runId'] == runId)
        .firstOrNull;

    expect(cli.process.kill(ProcessSignal.sigint), isTrue);
    await _until(
      () => finish(followUp['runId']) != null,
      timeout: const Duration(seconds: 4),
      describe: () => 'Queued turn did not stop promptly after SIGINT.',
    );
    expect(finish(followUp['runId'])?['status'], 'cancelled');
    expect(finish(original['runId'])?['status'], 'completed');
    expect(stale, isFalse);
    await cli.waitFor('Turn cancelled.');
    await cli.exit();
    expect(cli.output.toString(), isNot(contains('chunk 120')));
  }, skip: Platform.isWindows ? 'Requires POSIX SIGINT delivery' : false);

  test(
    'compiled plain CLI drops a first prompt interrupted during startup',
    () async {
      store.createSync();
      final endpoint = DaemonEndpoint(store.path);
      final startup = endpoint
          .file('daemon.start.lock')
          .openSync(mode: FileMode.append);
      startup.lockSync(FileLock.exclusive);
      try {
        final cli = await start();
        await cli.waitFor('you> ');
        await cli.send('interrupted first prompt');
        await _until(() => SessionStore(store).list().isNotEmpty);
        final session = SessionStore(store).list().single;
        expect(cli.process.kill(ProcessSignal.sigint), isTrue);
        await cli.waitFor('Turn cancelled.');
        expect(endpoint.file('daemon.json').existsSync(), isFalse);
        expect(
          Session.history(session).where((row) => row['type'] == 'runStarted'),
          isEmpty,
        );

        startup.unlockSync();
        await cli.send('next prompt');
        await cli.waitFor('You said: next prompt');
        await cli.exit();

        final turns = Session.history(
          session,
        ).where((row) => row['type'] == 'runStarted');
        expect(turns.single['message'], 'next prompt');
        expect(
          cli.output.toString(),
          isNot(contains('You said: interrupted first prompt')),
        );
      } finally {
        startup.closeSync();
      }
    },
    skip: Platform.isWindows ? 'Requires POSIX SIGINT delivery' : false,
  );

  test(
    'compiled exec cancels while a concurrent exec waits for startup',
    () async {
      store.createSync();
      final endpoint = DaemonEndpoint(store.path);
      final startup = endpoint
          .file('daemon.start.lock')
          .openSync(mode: FileMode.append);
      startup.lockSync(FileLock.exclusive);
      final clients = <Process>[];
      DaemonListener? readinessProbe;
      try {
        Future<
          ({Process process, Future<String> output, Future<String> diagnostics})
        >
        exec(String prompt) async {
          final process = await Process.start(binary, [
            'exec',
            '--json',
            ...options(),
            prompt,
          ]);
          clients.add(process);
          return (
            process: process,
            output: process.stdout.transform(utf8.decoder).join(),
            diagnostics: process.stderr.transform(utf8.decoder).join(),
          );
        }

        // Observe the first probe to establish that SIGINT is installed even
        // when the freshly built executable is slow to start under load.
        final listener = readinessProbe = (await DaemonListener.bind(
          store.path,
        ))!;
        final interrupted = await exec('interrupted prompt');
        final ping = await listener.server.first.timeout(
          const Duration(seconds: 15),
        );
        expect(ping.uri.path, '/rpc');
        await listener.close();
        readinessProbe = null;

        final waiting = await exec('waiting prompt');
        const deadline = Duration(seconds: 4);
        await expectLater(
          Future.any([
            interrupted.process.exitCode,
            waiting.process.exitCode,
          ]).timeout(const Duration(milliseconds: 500)),
          throwsA(isA<TimeoutException>()),
        );
        expect(interrupted.process.kill(ProcessSignal.sigint), isTrue);
        expect(await interrupted.process.exitCode.timeout(deadline), 3);
        expect(await interrupted.diagnostics, contains('Interrupted.'));
        expect(
          jsonDecode(await interrupted.output),
          containsPair('type', 'error'),
        );
        expect(endpoint.file('daemon.json').existsSync(), isFalse);
        expect(SessionStore(store).list(), isEmpty);

        startup.unlockSync();
        final exit = await waiting.process.exitCode.timeout(deadline);
        expect(exit, 0, reason: await waiting.diagnostics);
        final session = SessionStore(store).list().single;
        final started = Session.history(
          session,
        ).where((row) => row['type'] == 'runStarted');
        expect(started.single['message'], 'waiting prompt');
        expect(await waiting.output, contains('You said: waiting prompt'));
      } finally {
        try {
          for (final process in clients) {
            process.kill(ProcessSignal.sigkill);
            await process.exitCode;
          }
        } finally {
          try {
            await readinessProbe?.close();
          } finally {
            startup.closeSync();
          }
        }
      }
    },
    skip: Platform.isWindows ? 'Requires POSIX SIGINT delivery' : false,
  );

  test(
    'invalid exec options fail before reading an open stdin or starting a daemon',
    () async {
      for (final (flags, message) in [
        (
          ['--sandbox', '--no-sandbox'],
          'Choose either --sandbox or --no-sandbox',
        ),
        (['--max-turns', '0'], '--max-turns must be a positive integer'),
        (['--budget-usd', '-1'], '--budget-usd must be a nonnegative decimal'),
        (
          ['--schema', p.join(root.path, 'absent.json')],
          'Could not load a valid JSON Schema',
        ),
        (['--permission-mode', 'invalid'], 'Choose --permission-mode'),
        (['--session', ''], 'Expected a session ID'),
        (['--continue', '--session', 'conflict'], 'Conflicting options'),
        (
          ['--local', '--sandbox', '--no-sandbox'],
          'Choose either --sandbox or --no-sandbox',
        ),
      ]) {
        final process = await Process.start(binary, [
          'exec',
          '--json',
          ...options(),
          ...flags,
        ]);
        final output = process.stdout.transform(utf8.decoder).join();
        final errors = process.stderr.transform(utf8.decoder).join();
        try {
          // Keep the pipe open without writing any input or sending EOF.
          expect(await process.exitCode.timeout(const Duration(seconds: 5)), 1);
          expect(await errors, contains(message));
          final events = LineSplitter.split(await output).map(jsonDecode);
          expect(events.single, containsPair('type', 'error'));
          expect(store.existsSync(), isFalse);
        } finally {
          process.kill();
          await process.exitCode;
          await process.stdin.close();
        }
      }
    },
  );

  test(
    'idle eviction preserves pending work, live jobs and duplicate receipts',
    () async {
      final run = await Process.run(binary, [
        'exec',
        ...options(),
        'bootstrap',
      ]);
      expect(run.exitCode, 0, reason: run.stderr.toString());
      final histories = SessionStore(store);
      final target = histories.create(workspace);
      final id = p.basename(target.path);
      final client = await DaemonEndpoint(
        store.path,
      ).ensureRunning(start: false);
      addTearDown(client.close);

      Future<Json> turn(
        Directory session,
        String text, {
        String permissionMode = 'default',
      }) async =>
          await client.call('session.turn', {
                'sessionId': p.basename(session.path),
                'text': text,
                'requestId': newId(),
                'cwd': workspace.path,
                'config': config,
                'model': 'scripted:test',
                'permissionMode': permissionMode,
                'images': <String>[],
                'resume': false,
              })
              as Json;

      final pending = turn(target, 'write retained.txt once');
      unawaited(pending.then<void>((_) {}, onError: (Object _) {}));
      await _until(
        () => Session.history(
          target,
        ).any((row) => row['type'] == 'approvalRequested'),
      );
      final ticket = Session.history(
        target,
      ).singleWhere((row) => row['type'] == 'approvalRequested');

      final jobSession = Platform.isWindows
          ? null
          : histories.create(workspace);
      if (jobSession != null) {
        final job = await turn(
          jobSession,
          'shell-bg while [ ! -f finish ]; do sleep 0.1; done',
          permissionMode: 'bypassPermissions',
        );
        expect(job['status'], 'completed');
        expect(
          Session.history(
            jobSession,
          ).where((row) => row['type'] == 'jobSpawned'),
          hasLength(1),
        );
      }

      // Use a separate workspace so its turns pass the guard on sibling
      // effects while the original workspace has a live command.
      final pressure = Directory(p.join(root.path, 'pressure'))..createSync();
      for (var i = 0; i < 17; i++) {
        final outcome = await turn(histories.create(pressure), 'churn $i');
        expect(outcome['status'], 'completed');
      }
      if (jobSession != null) {
        final jobs = await turn(
          jobSession,
          'jobs',
          permissionMode: 'bypassPermissions',
        );
        final rows =
            (jsonDecode(jobs['answer'] as String) as Json)['jobs'] as List;
        expect(rows.single, containsPair('status', 'running'));
        File(p.join(workspace.path, 'finish')).createSync();
        await _until(
          () => Session.history(jobSession).any(
            (row) => row['type'] == 'jobFinished' && row['status'] == 'exited',
          ),
        );
      }

      final decision = {
        'sessionId': id,
        'origin': ticket['origin'],
        'grant': 'once',
        'approvalId': ticket['approvalId'],
        'payloadDigest': ticket['payloadDigest'],
      };
      expect(await client.call('approval.submit', decision), {
        'receipt': 'applied',
      });
      final outcome = await pending;
      expect(outcome['status'], 'completed');
      expect(
        File(p.join(workspace.path, 'retained.txt')).readAsStringSync(),
        'once',
      );
      final ready = await client
          .events({'sessionId': id, 'after': '${outcome['cursor']}'})
          .first
          .timeout(const Duration(seconds: 10));
      expect(ready['kind'], 'ready');
      // A new feed has a newer cursor than the evicted one. The journal and
      // approval receipt still belong to the same session.
      expect(ready['cursor'] as int, greaterThan(outcome['cursor'] as int));
      expect(await client.call('approval.submit', decision), {
        'receipt': 'duplicate',
      });
      expect(
        (await turn(target, 'reconnected'))['answer'],
        'You said: reconnected',
      );
      expect(
        Session.history(
          target,
        ).where((row) => row['type'] == 'approvalDecided'),
        hasLength(1),
      );
    },
  );

  Future<ProcessResult> source(
    List<String> args, {
    Map<String, String>? environment,
  }) => Process.run(Platform.resolvedExecutable, [
    'run',
    'test/fixtures/delayed_daemon.dart',
    ...args,
  ], environment: environment);

  test(
    'concurrent source execs wait for one delayed daemon and submit once',
    () async {
      final results = await Future.wait([
        for (final prompt in ['first prompt', 'second prompt'])
          source(['exec', '--json', ...options(), prompt]),
      ]);
      for (final (index, result) in results.indexed) {
        expect(result.exitCode, 0, reason: result.stderr.toString());
        final events = LineSplitter.split(
          result.stdout as String,
        ).map((row) => jsonDecode(row) as Json).toList();
        expect(
          events.where((row) => row['type'] == 'session_started'),
          hasLength(1),
        );
        expect(
          events.last['answer'],
          'You said: ${index == 0 ? 'first' : 'second'} prompt',
        );
      }
      expect(
        File(p.join(store.path, 'fixture-launches')).readAsLinesSync(),
        hasLength(1),
      );
      final messages = SessionStore(store)
          .list()
          .expand(Session.history)
          .where((row) => row['type'] == 'runStarted')
          .map((row) => row['message']);
      expect(messages, unorderedEquals(['first prompt', 'second prompt']));

      // Both launching clients have exited, and the detached daemon is still serving.
      final status = await Process.run(binary, [
        'daemon',
        'status',
        '--store',
        store.path,
      ]);
      expect(status.exitCode, 0, reason: status.stderr.toString());
    },
  );

  test(
    'a client replaces an idle daemon left running by another build',
    () async {
      store.createSync(recursive: true);
      final stale = await Process.start(
        Platform.resolvedExecutable,
        [
          'run',
          '-DHARNESS_VERSION=previous-build',
          'test/fixtures/delayed_daemon.dart',
          'daemon',
          'serve',
          '--store',
          store.path,
        ],
        environment: {'HARNESS_FIXTURE_DAEMON_DELAY': '0'},
      );
      unawaited(stale.stdin.close());
      final daemonLog = StringBuffer();
      stale.stdout.transform(utf8.decoder).listen(daemonLog.write);
      stale.stderr.transform(utf8.decoder).listen(daemonLog.write);
      unawaited(stale.exitCode.then((code) => daemonLog.write('exit $code')));
      addTearDown(() => stale.kill());
      final endpoint = DaemonEndpoint(store.path);
      await _until(
        () => endpoint.file('daemon.json').existsSync(),
        describe: () {
          final launches = File(p.join(store.path, 'fixture-launches'));
          return 'launches: ${launches.existsSync() ? launches.readAsStringSync() : '-'}; '
              'output: $daemonLog';
        },
        timeout: const Duration(seconds: 60),
      );
      final old = await endpoint.ensureRunning(start: false);
      final oldPid = ((await old.call('daemon.ping')) as Json)['pid'] as int;
      old.close();

      final result = await source(['exec', '--json', ...options(), 'hello']);
      expect(result.exitCode, 0, reason: result.stderr.toString());
      final events = LineSplitter.split(
        result.stdout as String,
      ).map((row) => jsonDecode(row) as Json).toList();
      expect(events.last['answer'], 'You said: hello');

      final launches = File(
        p.join(store.path, 'fixture-launches'),
      ).readAsLinesSync();
      expect(launches, hasLength(2));
      expect(int.parse(launches.first), oldPid);

      final replaced = await endpoint.ensureRunning(start: false);
      try {
        expect(
          ((await replaced.call('daemon.ping')) as Json)['build'],
          harnessVersion,
        );
      } finally {
        replaced.close();
      }
      expect(
        int.parse(endpoint.file('daemon.pid').readAsStringSync()),
        isNot(oldPid),
      );
    },
  );

  test('source exec preserves a daemon launcher failure diagnostic', () async {
    final result = await source(
      ['exec', '--json', ...options(), 'hello'],
      environment: {'HARNESS_FIXTURE_DAEMON_MODE': 'exit'},
    );
    expect(result.exitCode, 1);
    expect(
      result.stderr,
      contains('Harness daemon exited before it was ready'),
    );
    expect(result.stderr, contains('harness daemon serve --store DIR'));
    final event = jsonDecode((result.stdout as String).trim()) as Json;
    expect(event['type'], 'error');
    expect(
      event['message'],
      contains('Harness daemon exited before it was ready'),
    );
    expect(SessionStore(store).list(), isEmpty);
  });

  test('a launcher that remains unready hits the bounded deadline', () async {
    final result = await source(
      ['wait-for-daemon', store.path, '3000'],
      environment: {'HARNESS_FIXTURE_DAEMON_DELAY': '60000'},
    );
    expect(result.exitCode, 1);
    expect(
      result.stderr,
      contains('Harness daemon did not become ready within 3 seconds'),
    );
    expect(
      DaemonEndpoint(store.path).file('daemon.json').existsSync(),
      isFalse,
    );
  });

  test(
    'plain and exec use the default store when launched from home',
    () async {
      final env = {
        'HOME': workspace.path,
        'USERPROFILE': workspace.path,
        'HARNESS_LANG': 'en',
        if (Platform.environment['SystemRoot'] case final String systemRoot)
          'SystemRoot': systemRoot,
      };
      store = Directory(
        p.joinAll([
          workspace.path,
          if (Platform.isWindows) ...[
            'AppData',
            'Local',
          ] else ...[
            '.local',
            'share',
          ],
          'flutter-agent-harness',
          'store',
        ]),
      );
      Future<ProcessResult> run(List<String> args) => Process.run(
        binary,
        args,
        workingDirectory: workspace.path,
        environment: env,
        includeParentEnvironment: false,
      );
      Future<_Cli> plain(List<String> args) async {
        final cli = _Cli(
          await Process.start(
            binary,
            ['--plain', '--model', 'scripted:test', ...args],
            workingDirectory: workspace.path,
            environment: env,
            includeParentEnvironment: false,
          ),
        );
        addTearDown(cli.close);
        return cli;
      }

      final cli = await plain(['--standalone']);
      await cli.waitFor('you> ');
      await cli.send('hello standalone');
      await cli.waitFor('You said: hello standalone');
      await cli.exit();
      final metadata = DaemonEndpoint(store.path).file('daemon.json');
      expect(metadata.existsSync(), isFalse);
      final local = await run([
        'exec',
        '--local',
        '--model',
        'scripted:test',
        'hello local',
      ]);
      expect(local.exitCode, 0, reason: local.stderr.toString());
      expect(local.stdout, 'You said: hello local\n');
      expect(metadata.existsSync(), isFalse);
      final attached = await plain([]);
      await attached.waitFor('you> ');
      await attached.send('hello daemon');
      await attached.waitFor('You said: hello daemon');
      await attached.exit();
      expect(metadata.existsSync(), isTrue);

      final remote = await run([
        'exec',
        '--json',
        '--model',
        'scripted:test',
        'stream 3',
      ]);
      expect(remote.exitCode, 0, reason: remote.stderr.toString());
      final events = LineSplitter.split(
        remote.stdout as String,
      ).map((line) => jsonDecode(line) as Map).toList();
      expect(events.first['type'], 'session_started');
      expect(
        events
            .where((event) => event['type'] == 'assistant_delta')
            .map((event) => event['text'])
            .join(),
        'chunk 1 chunk 2 chunk 3',
      );
      expect(events.last['type'], 'turn_finished');
      final sessions = SessionStore(store).list();
      expect(sessions, hasLength(4));
      final home = workspace.resolveSymbolicLinksSync();
      for (final session in sessions) {
        final rows = Session.history(session).toList();
        expect(rows.first['workspace'], home);
        expect(
          rows.lastWhere((row) => row['type'] == 'runFinished')['status'],
          'completed',
        );
      }
    },
  );
}

Future<void> _until(
  bool Function() check, {
  String Function()? describe,
  Duration timeout = const Duration(seconds: 15),
}) async {
  final time = Stopwatch()..start();
  while (!check()) {
    if (time.elapsed > timeout) {
      throw TimeoutException(
        describe?.call() ?? 'Timed out waiting for daemon state',
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

final class _Cli {
  _Cli(this.process) {
    _stdout = process.stdout
        .transform(utf8.decoder)
        .listen((chunk) => output.write(chunk));
    _stderr = process.stderr
        .transform(utf8.decoder)
        .listen((chunk) => diagnostics.write(chunk));
  }

  final Process process;
  final output = StringBuffer(), diagnostics = StringBuffer();
  late final StreamSubscription<String> _stdout, _stderr;

  Future<void> waitFor(String text, {int occurrences = 1}) => _until(
    () => text.allMatches(output.toString()).length >= occurrences,
    describe: () =>
        'Expected $text. Output: $output\nDiagnostics: $diagnostics',
  );

  Future<void> send(String text) async {
    process.stdin.writeln(text);
    await process.stdin.flush();
  }

  Future<void> exit() async {
    await send('/exit');
    expect(
      await process.exitCode.timeout(const Duration(seconds: 10)),
      0,
      reason: diagnostics.toString(),
    );
  }

  Future<void> close() async {
    process.kill();
    await process.exitCode;
    await _stdout.cancel();
    await _stderr.cancel();
  }
}
