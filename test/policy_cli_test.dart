import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';

import '../example/harness.dart' as harness;

void main() {
  test(
    'the simulator uses the four permission modes without writing state',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      const tools = ['read_file', 'edit_file', 'run_command', 'run_shell'];
      const verdicts = {
        'default': ['allow', 'ask', 'ask', 'ask'],
        'acceptEdits': ['allow', 'allow', 'ask', 'ask'],
        'plan': ['allow', 'deny', 'deny', 'deny'],
        'bypassPermissions': ['allow', 'allow', 'allow', 'allow'],
      };
      for (final entry in verdicts.entries) {
        for (final (index, tool) in tools.indexed) {
          final output = <String>[];
          await runZoned(
            () => harness.main([
              'policy',
              'simulate',
              '--workspace',
              root.path,
              '--permission-mode',
              entry.key,
              '--tool',
              tool,
              '--arguments',
              jsonEncode(switch (tool) {
                'run_command' => {
                  'executable': 'dart',
                  'args': ['check.dart'],
                },
                'run_shell' => {'command': 'printf hello'},
                _ => {'path': 'calc.dart'},
              }),
            ]),
            zoneSpecification: ZoneSpecification(
              print: (_, _, _, line) => output.add(line),
            ),
          );
          expect(
            jsonDecode(output.single)['verdict'],
            entry.value[index],
            reason: '${entry.key}: $tool',
          );
        }
      }
      expect(root.listSync(), isEmpty);
    },
  );
}
