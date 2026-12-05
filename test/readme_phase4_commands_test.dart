import 'dart:io';
import 'package:test/test.dart';

void main() {
  if (Platform.isWindows) return;
  test(
    'published commands exercise streaming, steering, restart, compaction and top-up',
    () async {
      final block = RegExp(
        r'## Native providers and long-running tasks[\s\S]*?```sh\n([\s\S]*?)\n```',
      ).firstMatch(File('README.md').readAsStringSync());
      expect(block, isNotNull);
      final result = await Process.run('sh', ['-eu', '-c', block![1]!]);
      expect(result.exitCode, 0, reason: '${result.stdout} ${result.stderr}');
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
