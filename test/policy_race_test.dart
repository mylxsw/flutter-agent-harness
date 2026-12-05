import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';

void main() {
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
          errors = held.stderr.drain<void>();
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
        await errors;
      }
      expect(await held.exitCode, 2);
      final text = await output;
      expect(text, contains('grantRevoked'));
      expect(text, isNot(contains('jobSpawned')));
    },
    timeout: const Timeout(Duration(minutes: 1)),
  );
}
