import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:flutter_agent_harness/durable.dart';

void main() {
  test(
    'acknowledging revocation lets the active writer finish consuming its request',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final workspace = Directory('${root.path}/work')..createSync();
      final dir = SessionStore(
        Directory('${root.path}/store'),
      ).create(workspace);
      final writer = await SessionWriter.open(dir);
      addTearDown(writer.close);
      writer.record({'type': 'grantRecorded', 'grantId': 'g'});
      final session = DurableSession(dir);
      final receipt = session.revokeGrant('g', 'r');
      final pending = await Stream.periodic(const Duration(milliseconds: 10))
          .map(
            (_) => session.controls.existsSync()
                ? session.controls
                      .listSync()
                      .whereType<File>()
                      .where((f) => f.path.contains('revoke-'))
                      .firstOrNull
                : null,
          )
          .firstWhere((f) => f != null)
          .timeout(const Duration(seconds: 5));
      writer.record(jsonDecode(pending!.readAsStringSync()));
      expect((await receipt)['grantId'], 'g');
      // Force the submitter to observe the receipt before the writer unlinks it.
      pending.deleteSync();
    },
  );

  test(
    'revocation after proposal prevents spawning, even after a restart',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/w')..createSync();
      File(
        '${work.path}/check.dart',
      ).writeAsStringSync("void main()=>print('PASS');");
      final store = '${root.path}/store';
      List<String> cli(List<String> args) => [
        'example/harness.dart',
        ...args,
        '--store',
        store,
      ];
      Future<ProcessResult> run(List<String> args) =>
          Process.run(Platform.resolvedExecutable, cli(args));
      final id = (await run([
        'new',
        '--workspace',
        work.path,
      ])).stdout.toString().trim();
      final first = await Process.start(
        Platform.resolvedExecutable,
        cli(['send', '--id', id, '--message', 'run dart check.dart']),
      );
      final stdout = first.stdout.drain<void>(),
          stderr = first.stderr.drain<void>();
      first.stdin.writeln('s');
      await first.stdin.close();
      expect(await first.exitCode, 0);
      await Future.wait([stdout, stderr]);
      final grant = jsonDecode(
        (await run(['rules', 'list', '--id', id])).stdout,
      )['grantId'];
      final held = await Process.start(
        Platform.resolvedExecutable,
        cli(['send', '--id', id, '--message', 'run dart check.dart']),
        environment: {'HARNESS_TEST_HOLD_BEFORE': 'execution'},
      );
      final output = utf8.decoder.bind(held.stdout).join(),
          errors = utf8.decoder.bind(held.stderr).join();
      final control = Directory('$store/$id/control');
      File? marker;
      final deadline = DateTime.now().add(const Duration(seconds: 15));
      while (marker == null && DateTime.now().isBefore(deadline)) {
        if (control.existsSync())
          marker = control
              .listSync()
              .whereType<File>()
              .where((f) => f.path.contains('held-'))
              .firstOrNull;
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }
      try {
        expect(marker, isNotNull);
        final revoked = await run([
          'rules',
          'revoke',
          '--id',
          id,
          '--grant',
          grant,
        ]);
        expect(revoked.exitCode, 0, reason: revoked.stderr.toString());
      } finally {
        marker?.deleteSync();
        await held.stdin.close();
        await held.exitCode;
      }
      expect(await held.exitCode, 2, reason: await errors);
      final text = await output;
      expect(text, contains('grantRevoked'));
      expect(text, isNot(contains('jobSpawned')));
    },
    timeout: const Timeout(Duration(minutes: 1)),
  );
}
