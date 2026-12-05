import 'dart:io';
import 'package:test/test.dart';

void main() {
  if (Platform.isWindows) return;
  test(
    'the published offline demo repairs, reuses, revokes and cancels',
    () async {
      final readme = File('README.md').readAsStringSync();
      final script = RegExp(
        r'## Coding agent and permissions[\s\S]*?```sh\n([\s\S]*?)\n```',
      ).firstMatch(readme);
      expect(script, isNotNull);
      final run = await Process.run('sh', ['-eu', '-c', script![1]!]);
      expect(run.exitCode, 0, reason: run.stderr.toString());
      expect(run.stdout, contains('Check passed (exit 0)'));
      expect(run.stdout, contains('exit 0: PASS'));
      expect(run.stdout, contains('Cancel requested'));
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
