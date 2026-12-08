@Timeout(Duration(minutes: 2))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/session.dart';
import 'package:harness_cli/src/daemon/transport.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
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
  Future<_Cli> start([List<String> args = const []]) async {
    final cli = _Cli(
      await Process.start(
        binary,
        ['--plain', ...options(), ...args],
        environment: {'HARNESS_LANG': 'en'},
      ),
    );
    addTearDown(cli.close);
    return cli;
  }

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

  test(
    'standalone and exec local bypass daemon discovery; default exec streams',
    () async {
      final cli = await start(['--standalone']);
      await cli.waitFor('you> ');
      await cli.send('hello standalone');
      await cli.waitFor('You said: hello standalone');
      await cli.exit();
      final metadata = DaemonEndpoint(store.path).file('daemon.json');
      expect(metadata.existsSync(), isFalse);
      final local = await Process.run(binary, [
        'exec',
        '--local',
        ...options(),
        'hello local',
      ]);
      expect(local.exitCode, 0, reason: local.stderr.toString());
      expect(local.stdout, 'You said: hello local\n');
      expect(metadata.existsSync(), isFalse);
      final remote = await Process.run(binary, [
        'exec',
        '--json',
        ...options(),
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
      expect(metadata.existsSync(), isTrue);
    },
  );
}

Future<void> _until(
  bool Function() check, {
  String Function()? describe,
}) async {
  final time = Stopwatch()..start();
  while (!check()) {
    if (time.elapsed > const Duration(seconds: 15)) {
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

  Future<void> waitFor(String text) => _until(
    () => output.toString().contains(text),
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
