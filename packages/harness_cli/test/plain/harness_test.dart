import '../support/cli_terminal.dart';
import 'dart:convert';
import 'dart:io';
import 'package:harness_cli/harness_cli.dart';
import 'package:harness_cli/src/app/providers.dart';
import 'package:harness_cli/src/app/scripted_client.dart';
import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:test/test.dart';

class OfflineFactory extends ClientFactory {
  @override
  ModelClient build(
    Json profile,
    Map<String, String> env, {
    required String apiKey,
  }) => ScriptedClient();
}

void main() {
  late Directory root, work;
  late File config;
  late SessionStore store;
  final provider = providers.keys.first;
  setUp(() {
    root = Directory.systemTemp.createTempSync();
    work = Directory('${root.path}/work')..createSync();
    config = File('${root.path}/config.json');
    store = SessionStore(Directory('${root.path}/store'));
  });
  tearDown(() => root.deleteSync(recursive: true));
  Future<TestTerminal> drive(
    List<String> args,
    List<(String, String)> steps, {
    int code = 0,
  }) async {
    final terminal = TestTerminal(steps.toList());
    final host = HarnessHost(
      terminal,
      Platform.operatingSystem,
      {
        'HARNESS_CONFIG': config.path,
        'HARNESS_STORE': store.directory.path,
        'MY_TEST_KEY': 'secret-test-value',
      },
      work,
      clients: OfflineFactory(),
    );
    final result = await Harness(host).run(args);
    expect(result, code, reason: terminal.errors.join());
    expect(terminal.steps, isEmpty);
    return terminal;
  }

  test('assistant chunks precede usage in separate terminal writes', () async {
    final t = await drive(
      ['--model', 'scripted:test'],
      [('you> ', 'stream 3'), ('you> ', '/exit')],
    );
    expect(
      t.writes,
      containsAllInOrder([
        'chunk 1 ',
        'chunk 2 ',
        'chunk 3',
        predicate<String>((s) => s.contains('usage:')),
      ]),
    );
  });
  test('typed-ahead approval and EOF cannot grant an edit', () async {
    final t = await drive(
      ['--model', 'scripted:test'],
      [('you> ', 'write note.txt secret\ny'), ('approve> ', '<EOF>')],
    );
    expect(t.writes.join(), contains('discarded'));
    expect(File('${work.path}/note.txt').existsSync(), isFalse);
  });
  test(
    'a paused turn survives EOF and accepts a top-up after restart',
    () async {
      config.writeAsStringSync(
        jsonEncode({
          'schemaVersion': 1,
          'defaultProfile': 'limited',
          'profiles': {
            'limited': {
              'provider': provider,
              'model': 'fixture',
              'apiKeyEnv': 'MY_TEST_KEY',
              'maxOutputTokens': 12,
              'limits': {'turnTokens': 1},
            },
          },
        }),
      );
      await drive([], [('you> ', 'hello'), ('paused> ', '<EOF>')]);
      final t = await drive(
        ['--resume'],
        [('paused> ', 't 40000'), ('you> ', '/exit')],
      );
      expect(t.writes, contains('You said: hello'));
      final rows = Session.history(store.list().single);
      expect(rows.where((r) => r['type'] == 'runStarted'), hasLength(1));
      expect(rows.where((r) => r['type'] == 'budgetExtended'), hasLength(1));
    },
  );
  test(
    'named model switches record the selected profile without editing config',
    () async {
      final original = jsonEncode({
        'schemaVersion': 1,
        'defaultProfile': 'first',
        'profiles': {
          for (final name in ['first', 'second'])
            name: {
              'provider': provider,
              'model': name,
              'apiKeyEnv': 'MY_TEST_KEY',
            },
        },
      });
      config.writeAsStringSync(original);
      // The first start upgrades the file once; switching models after
      // that never edits it.
      await drive([], [('you> ', '/exit')]);
      final upgraded = config.readAsStringSync();
      expect(jsonDecode(upgraded)['schemaVersion'], 2);
      expect(
        File('${config.parent.path}/config.v1.json').readAsStringSync(),
        original,
      );
      await drive([], [
        ('you> ', 'hello'),
        ('you> ', '/model second'),
        ('you> ', 'again'),
        ('you> ', '/exit'),
      ]);
      final history = Session.history(store.list().single);
      expect(
        history
            .where((e) => e['type'] == 'configSnapshot')
            .map((e) => e['model']['profile']),
        ['first', 'second'],
      );
      expect(config.readAsStringSync(), upgraded);
    },
  );
  test(
    'unknown local commands and invalid tiers never start a conversation',
    () async {
      final t = await drive(
        ['--model', 'scripted:test'],
        [
          ('you> ', '/tier safe extra'),
          ('you> ', '/hlep'),
          ('you> ', '<interrupt>'),
        ],
      );
      expect(t.writes.join(), contains('Usage: /tier'));
      expect(t.writes.join(), contains('Did you mean /help?'));
      expect(store.list(), isEmpty);
    },
  );
  test(
    'init flags preserve the default and refuse destructive replacements',
    () async {
      final args = [
        'init',
        '--non-interactive',
        '--provider',
        provider,
        '--model',
        'first',
        '--name',
        'demo',
        '--api-key-env',
        'MY_TEST_KEY',
      ];
      await drive(args, []);
      final first = config.readAsStringSync();
      await drive(args, [], code: 1);
      expect(config.readAsStringSync(), first);
      await drive([...args, '--name', 'other', '--no-default'], []);
      final display = (await drive(['config', 'show'], [])).writes.join();
      expect(jsonDecode(display)['defaultModel'], 'demo');
      expect(display, isNot(contains('secret-test-value')));
    },
  );
  test(
    'credentials are rejected as key variable names without echoing the value',
    () async {
      final result = await drive(
        [
          'init',
          '--non-interactive',
          '--provider',
          provider,
          '--api-key-env',
          'sk_abcd1234',
        ],
        [],
        code: 1,
      );
      expect(result.errors.join(), isNot(contains('sk_abcd1234')));
      expect(config.existsSync(), isFalse);
    },
  );
  test('bad profile constraints fail before starting the REPL', () async {
    config.writeAsStringSync(
      jsonEncode({
        'schemaVersion': 1,
        'profiles': {
          'bad': {
            'provider': provider,
            'model': 'fixture',
            'prices': {
              'inputPerMillion': -1,
              'outputPerMillion': 1,
              'currency': 'USD',
            },
          },
        },
      }),
    );
    await drive(['config', 'show'], [], code: 1);
  });
  test(
    'an idle process creates no session and rejects stores inside the workspace',
    () async {
      await drive(['--model', 'scripted:test'], [('you> ', '/quit')]);
      expect(store.directory.existsSync(), isFalse);
      await drive(
        ['--model', 'scripted:test', '--store', '${work.path}/sessions'],
        [],
        code: 1,
      );
      expect(work.listSync(), isEmpty);
    },
  );
  test(
    'an existing workspace rule can be revoked from another session',
    () async {
      await drive(
        ['--model', 'scripted:test'],
        [
          ('you> ', 'write one.txt first'),
          ('approve> ', 'a'),
          ('you> ', '/exit'),
        ],
      );
      final id = Session.history(
        store.list().single,
      ).firstWhere((r) => r['type'] == 'approvalDecided')['ruleId'];
      File('${work.path}/one.txt').deleteSync();
      await drive(
        ['--model', 'scripted:test'],
        [
          ('you> ', '/rules revoke $id'),
          ('you> ', 'write one.txt second'),
          ('approve> ', 'n'),
          ('you> ', '/exit'),
        ],
      );
      expect(File('${work.path}/one.txt').existsSync(), isFalse);
    },
  );
  test(
    'free text and declined questions return to the same conversation',
    () async {
      final t = await drive(
        ['--model', 'scripted:test'],
        [
          ('you> ', 'ask Your name?'),
          ('answer> ', 'Ada'),
          ('you> ', 'ask Again?'),
          ('answer> ', '/decline'),
          ('you> ', '/exit'),
        ],
      );
      expect(t.writes, containsAllInOrder(['Hello, Ada', 'No answer given']));
    },
  );
  test(
    'shows the edit diff before approval and obeys a scoped session grant',
    () async {
      File('${work.path}/note.txt').writeAsStringSync('draft\n');
      final t = await drive(
        ['--model', 'scripted:test'],
        [
          ('you> ', 'edit note.txt draft ready'),
          ('approve> ', 's'),
          ('you> ', 'edit note.txt ready done'),
          ('you> ', '/exit'),
        ],
      );
      final output = t.writes.join();
      expect(
        output.indexOf('-draft'),
        inInclusiveRange(0, output.indexOf('approve> ')),
      );
      expect(
        output.indexOf('+ready'),
        inInclusiveRange(0, output.indexOf('approve> ')),
      );
      expect('approve> '.allMatches(output), hasLength(1));
    },
  );
  test(
    'explicit compaction obtains a valid summary from the selected offline model',
    () async {
      config.writeAsStringSync(
        jsonEncode({
          'schemaVersion': 1,
          'profiles': {
            'fixture': {
              'provider': provider,
              'model': 'fixture',
              'contextWindow': 15000,
              'maxOutputTokens': 100,
              'apiKeyEnv': 'MY_TEST_KEY',
            },
          },
        }),
      );
      File('${work.path}/note.txt').writeAsStringSync('a' * 2400);
      await drive([], [
        ('you> ', 'bulk note.txt 9'),
        ('you> ', 'hello'),
        ('you> ', '/compact now'),
        ('you> ', '/exit'),
      ]);
      final rows = Session.history(store.list().single);
      expect(
        rows.where((e) => e['type'] == 'compactionCommitted').last['method'],
        'model',
      );
    },
  );
  test(
    'interrupting a question cancels the turn and accepts a new message',
    () async {
      await drive(
        ['--model', 'scripted:test'],
        [
          ('you> ', 'ask Color?'),
          ('answer> ', '<interrupt>'),
          ('you> ', 'hello'),
          ('you> ', '/exit'),
        ],
      );
      final rows = Session.history(store.list().single);
      expect(
        rows.where((e) => e['type'] == 'runFinished').map((e) => e['status']),
        ['cancelled', 'completed'],
      );
    },
  );
}
