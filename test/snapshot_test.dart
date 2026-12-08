import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';

void main() {
  test(
    'configuration exposes the resource boundaries without environment values',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final result = await Process.run(
        Platform.resolvedExecutable,
        [
          'example/harness.dart',
          'config',
          '--workspace',
          root.path,
          '--permission-mode',
          'acceptEdits',
          '--pass-env',
          'FIXTURE_SECRET',
        ],
        environment: {'FIXTURE_SECRET': 'secret-value-fixture'},
      );
      expect(result.exitCode, 0);
      final text = result.stdout.toString();
      expect(text, isNot(contains('secret-value-fixture')));
      final snap = jsonDecode(text);
      expect(snap['command']['environmentNames'], contains('FIXTURE_SECRET'));
      final isolation = snap['command']['osIsolation'] as Map;
      final verified = isolation['available'] == true;
      if (verified) {
        expect(isolation['mechanism'], isIn(['seatbelt', 'bubblewrap']));
        expect(isolation['enabled'], isTrue);
      } else {
        expect(isolation['mechanism'], 'none');
        expect(
          isolation['warning'],
          contains('Shell commands require confirmation'),
        );
      }
      final tools = snap['tools'] as List;
      expect(
        tools.singleWhere((t) => t['name'] == 'run_command')['resourceKind'],
        'command',
      );
      expect(snap['policy']['matrix'], {
        'read': 'allow',
        'write': verified ? 'allow' : 'ask',
        'exec': 'ask',
      });
    },
  );
}
