import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';

void main() {
  test(
    'the simulator uses the same nine default verdicts without writing state',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      for (final tier in ['safe', 'semi_auto', 'yolo']) {
        for (final tool in ['read_file', 'edit_file', 'run_command']) {
          final result = await Process.run(Platform.resolvedExecutable, [
            'example/harness.dart',
            'policy',
            'simulate',
            '--workspace',
            root.path,
            '--tier',
            tier,
            '--tool',
            tool,
            '--arguments',
            jsonEncode(
              tool == 'run_command'
                  ? {
                      'executable': 'dart',
                      'args': ['check.dart'],
                    }
                  : {'path': 'calc.dart'},
            ),
          ]);
          expect(result.exitCode, 0, reason: result.stderr.toString());
          expect(
            jsonDecode(result.stdout)['verdict'],
            tool == 'read_file' ||
                    tier == 'yolo' ||
                    (tier == 'semi_auto' &&
                        tool == 'edit_file' &&
                        jsonDecode(result.stdout)['resource']['sandbox'] ==
                            true)
                ? 'allow'
                : 'ask',
          );
        }
      }
      expect(root.listSync(), isEmpty);
    },
  );
}
