@Tags(['live'])
library;

import 'dart:convert';
import 'dart:io';
import 'package:harness_cli/harness_cli.dart';
import 'package:harness_cli/src/app/providers.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:test/test.dart';
import '../support/cli_terminal.dart';

void main() {
  for (final name in providers.keys) {
    final prefix = providers[name]!.$1;
    final key = '${prefix}_API_KEY';
    final profile = defaults(name);
    profile['apiKeyEnv'] = key;
    profile['baseUrl'] =
        Platform.environment['${prefix}_BASE_URL'] ?? profile['baseUrl'];
    profile['model'] =
        Platform.environment['${prefix}_MODEL'] ?? profile['model'];
    test(
      '$name edits a disposable workspace and recalls the edit',
      () async {
        final root = Directory.systemTemp.createTempSync();
        addTearDown(() => root.deleteSync(recursive: true));
        final work = Directory('${root.path}/work')..createSync();
        final note = File('${work.path}/note.txt')
          ..writeAsStringSync('Status: draft\n');
        final config = File('${root.path}/config.json')
          ..writeAsStringSync(
            jsonEncode({
              'schemaVersion': 2,
              'connections': {
                'live': {
                  'protocol': name,
                  'apiKeyEnv': profile['apiKeyEnv'],
                  'baseUrl': profile['baseUrl'],
                  'stream': true,
                },
              },
              'defaultModel': "live/${profile['model']}",
            }),
          );
        final store = SessionStore(Directory('${root.path}/store'));
        final terminal = TestTerminal([
          (
            'you> ',
            'Read note.txt and edit draft to ready. Preserve all other bytes including the final newline.',
          ),
          ('you> ', 'What did you change in the previous turn?'),
          ('you> ', 'Run dart --version and report the result.'),
          ('approve> ', 'y'),
          ('you> ', 'Count slowly from 1 to 200, one number per line.'),
          ('1', '<interrupt>'),
          ('you> ', 'Reply with hello.'),
          ('you> ', '/exit'),
        ]);
        final env = {
          ...Platform.environment,
          'HARNESS_CONFIG': config.path,
          'HARNESS_STORE': store.directory.path,
        };
        final code = await Harness(
          HarnessHost(terminal, Platform.operatingSystem, env, work),
        ).run(['--permission-mode', 'acceptEdits']);
        expect(code, 0);
        expect(note.readAsStringSync(), 'Status: ready\n');
        final finished = Session.history(
          store.list().single,
        ).where((e) => e['type'] == 'runFinished').toList();
        expect(
          finished[1]['answer'].toString().toLowerCase(),
          contains('ready'),
        );
        expect(finished[2]['answer'], contains('Dart'));
        expect(finished[3]['status'], 'cancelled');
        expect(finished[4]['status'], 'completed');
      },
      skip: (Platform.environment[key] ?? '').isEmpty
          ? '$key is absent'
          : false,
      timeout: const Timeout(Duration(minutes: 6)),
    );
  }
}
