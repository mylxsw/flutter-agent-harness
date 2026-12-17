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

  test(
    'selects configured members and preserves selection after invalid commands',
    () async {
      config.writeAsStringSync(
        jsonEncode({
          'schemaVersion': 2,
          'agents': {
            for (final name in ['proofreader', 'copywriter'])
              name: {
                'model': 'scripted:test',
                'instructions': 'Use the requested tone.',
              },
          },
        }),
      );
      final terminal = await drive(
        ['--agent', 'proofreader'],
        [
          ('you> ', '/agents'),
          ('you> ', '/agents copywriter'),
          ('you> ', '/agents copywriter extra'),
          ('you> ', '/agents missing'),
          ('you> ', '/agent'),
          ('you> ', 'test selection'),
          ('you> ', '/exit'),
        ],
      );
      expect(
        terminal.writes.join(),
        matches(
          RegExp(
            r'proofreader  scripted:test[\s\S]*copywriter  scripted:test[\s\S]*'
            r'Agent: copywriter[\s\S]*Usage: /agents \[NAME\][\s\S]*'
            r'Unknown agent[\s\S]*Agent: copywriter',
          ),
        ),
      );
      final journals = Directory('${store.directory.path}/agent-sessions')
          .listSync(recursive: true)
          .whereType<File>()
          .where((file) => file.path.endsWith('events.jsonl'));
      final created = Session.history(journals.single.parent).first;
      expect(created['agent']['name'], 'copywriter');
    },
  );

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
  test(
    'compaction counts toward session usage, separate from context',
    () async {
      config.writeAsStringSync(
        jsonEncode({
          'schemaVersion': 2,
          'connections': {
            'fixture': {
              'protocol': provider,
              'baseUrl': 'https://fixture.invalid',
              'apiKeyEnv': 'MY_TEST_KEY',
            },
          },
          'defaultModel': 'roomy',
          'aliases': {
            for (final (name, window) in [('roomy', 64000), ('small', 5000)])
              name: {
                'model': 'fixture/fixture',
                'contextWindow': window,
                'maxOutputTokens': 256,
                if (name == 'small') 'contextCompactionRatio': 0.5,
              },
          },
        }),
      );
      File('${work.path}/big.txt').writeAsStringSync('abcd' * 1700);
      final terminal = await drive([], [
        ('you> ', 'read big.txt'),
        ('you> ', 'read big.txt'),
        ('you> ', '/model small'),
        ('you> ', '/config'),
        ('you> ', '/compact'),
        ('you> ', '/usage'),
        ('you> ', '/exit'),
      ]);
      final events = Session.history(store.list().single);
      final responses = events.where((e) => e['type'] == 'modelResponded');
      expect(responses.where((e) => e['purpose'] == 'compaction'), isNotEmpty);
      final (incoming, outgoing) = responses.fold(
        (0, 0),
        (sum, row) => (
          sum.$1 + (row['usage']['inputTokens'] as int),
          sum.$2 + (row['usage']['outputTokens'] as int),
        ),
      );
      final lastRequestInput =
          responses.lastWhere(
                (e) => e['purpose'] == 'turn',
              )['usage']['inputTokens']
              as int;
      final output = terminal.writes.join();
      expect(output, contains('contextCompactionRatio'));
      expect('usage:'.allMatches(output), hasLength(3));
      expect(output, contains('Reported totals  $incoming in / $outgoing out'));
      expect(output, contains('ctx $lastRequestInput/64000'));
      expect(output, matches(r'Current context +[0-9]+/5000 .* estimated'));
      expect(incoming, greaterThan(lastRequestInput));
    },
  );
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
          'schemaVersion': 2,
          'connections': {
            'fixture': {
              'protocol': provider,
              'baseUrl': 'https://fixture.invalid',
              'apiKeyEnv': 'MY_TEST_KEY',
            },
          },
          'defaultModel': 'limited',
          'aliases': {
            'limited': {
              'model': 'fixture/fixture',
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
        'schemaVersion': 2,
        'connections': {
          'fixture': {
            'protocol': provider,
            'baseUrl': 'https://fixture.invalid',
            'apiKeyEnv': 'MY_TEST_KEY',
          },
        },
        'defaultModel': 'first',
        'aliases': {
          for (final name in ['first', 'second'])
            name: {'model': 'fixture/$name'},
        },
      });
      config.writeAsStringSync(original);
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
      expect(config.readAsStringSync(), original);
    },
  );
  test(
    'unknown local commands and invalid permission modes never start a conversation',
    () async {
      final t = await drive(
        ['--model', 'scripted:test'],
        [
          ('you> ', '/permissions default extra'),
          ('you> ', '/hlep'),
          ('you> ', '<interrupt>'),
        ],
      );
      expect(t.writes.join(), contains('Usage: /permissions [MODE]'));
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
        'schemaVersion': 2,
        'connections': {
          'fixture': {
            'protocol': provider,
            'baseUrl': 'https://fixture.invalid',
            'apiKeyEnv': 'MY_TEST_KEY',
          },
        },
        'aliases': {
          'bad': {
            'model': 'fixture/fixture',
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
  test('a plain session can use a store inside the workspace', () async {
    store = SessionStore(Directory('${work.path}/sessions'));
    await drive(['--model', 'scripted:test'], [('you> ', '/quit')]);
    expect(store.directory.existsSync(), isFalse);
    final terminal = await drive(
      ['--model', 'scripted:test'],
      [('you> ', 'hello'), ('you> ', '/exit')],
    );
    expect(terminal.writes.join(), contains('You said: hello'));
    expect(store.list(), hasLength(1));
  });
  test(
    'an existing workspace rule can be revoked from another session',
    () async {
      store = SessionStore(Directory('${work.path}/sessions'));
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
          'schemaVersion': 2,
          'connections': {
            'fixture': {
              'protocol': provider,
              'baseUrl': 'https://fixture.invalid',
              'apiKeyEnv': 'MY_TEST_KEY',
            },
          },
          'defaultModel': 'fixture',
          'aliases': {
            'fixture': {
              'model': 'fixture/fixture',
              'contextWindow': 15000,
              'maxOutputTokens': 100,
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
