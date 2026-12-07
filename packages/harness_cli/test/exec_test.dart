import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:harness_cli/harness_cli.dart';
import 'package:test/test.dart';

import 'support/cli_terminal.dart';

final class _Answer extends ClientFactory implements ModelClient {
  final String text;
  const _Answer(this.text);

  @override
  String get adapter => 'fixture';

  @override
  ModelClient build(
    Json profile,
    Map<String, String> env, {
    required String apiKey,
  }) => this;

  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    yield TextDelta(text);
    yield AttemptCompleted('endTurn', 'answer');
  }
}

void main() {
  late Directory root, work;
  late File config;
  late File projectHooks;

  setUp(() {
    root = Directory.systemTemp.createTempSync('exec-test-');
    work = Directory('${root.path}/work')..createSync();
    config = File('${root.path}/config.json');
    (Directory('${work.path}/.harness')).createSync();
    projectHooks = File('${work.path}/.harness/hooks.json');
    File('${work.path}/note.txt').writeAsStringSync('readable');
  });

  tearDown(() => root.deleteSync(recursive: true));

  Future<({int code, String out, String errors})> run(
    List<String> args, {
    List<String>? input,
    ClientFactory clients = const ClientFactory(),
  }) async {
    final terminal = TestTerminal([]);
    final host = HarnessHost(
      terminal,
      Platform.operatingSystem,
      {
        'HARNESS_CONFIG': config.path,
        'HARNESS_STORE': '${root.path}/store',
        'FIXTURE_TOKEN': 'private-fixture-value',
        'PATH': Platform.environment['PATH'] ?? '',
      },
      work,
      clients: clients,
    );
    if (input != null) {
      input.forEach(terminal.input.add);
      unawaited(terminal.input.close());
    }
    final code = await Harness(host).run(['--model', 'scripted:test', ...args]);
    return (
      code: code,
      out: terminal.writes.join(),
      errors: terminal.errors.join(),
    );
  }

  List<Json> events(String text) => const LineSplitter()
      .convert(text)
      .map((line) => jsonDecode(line) as Json)
      .toList();

  test('reads a multiline stdin prompt and streams only NDJSON', () async {
    final result = await run(['exec', '--json'], input: ['line 1', 'line 2']);
    expect(result.code, 0, reason: result.errors);
    final rows = events(result.out);
    expect(rows.map((row) => row['type']), [
      'session_started',
      'turn_started',
      'assistant_delta',
      'usage',
      'turn_finished',
    ]);
    expect(rows[2]['text'], 'You said: line 1\nline 2');
    expect(rows.last['answer'], rows[2]['text']);
    expect(rows.last['sessionId'], rows.first['sessionId']);
    expect(rows.last['turnId'], rows[1]['turnId']);
  });

  test(
    'exec and -p share persisted sessions and allow -- in a prompt',
    () async {
      final first = await run(['exec', '--json', '--', '-p means print']);
      expect(first.code, 0);
      final id = events(first.out).first['sessionId'] as String;
      expect(events(first.out).last['answer'], 'You said: -p means print');
      final continued = await run(['-p', '-c', 'recall means print']);
      expect(continued.code, 0);
      expect(continued.out, 'Earlier you said: -p means print\n');
      final named = await run(['-p', '--session', id, 'recall -p']);
      expect(named.code, 0);
      expect(named.out, continued.out);
    },
  );

  test('tool lifetime and usage appear with stable call IDs', () async {
    final result = await run(['-p', '--json', 'read note.txt']);
    expect(result.code, 0, reason: result.errors);
    final rows = events(result.out);
    final started = rows.singleWhere((row) => row['type'] == 'tool_started');
    final finished = rows.singleWhere((row) => row['type'] == 'tool_finished');
    expect(started['name'], 'read_file');
    expect(finished['toolCallId'], started['toolCallId']);
    expect(finished['status'], 'ok');
    expect(rows.last['answer'], 'readable');
  });

  test(
    'schema validation supports local refs and returns structured JSON',
    () async {
      final schema = File('${root.path}/schema.json')
        ..writeAsStringSync('''
{"type":"object","properties":{"ok":{"\$ref":"#/definitions/ok"}},
 "definitions":{"ok":{"const":true}},"required":["ok"],"additionalProperties":false}
''');
      final flags = ['exec', '--json', '--schema', schema.path, 'answer'];
      final valid = await run(flags, clients: const _Answer('{"ok":true}'));
      expect(valid.code, 0, reason: valid.errors);
      expect(events(valid.out).last['answer'], {'ok': true});
      for (final answer in ['{"ok":false}', 'ordinary text']) {
        final invalid = await run(flags, clients: _Answer(answer));
        expect(invalid.code, 1);
        expect(invalid.errors, contains('Schema'));
        final rows = events(invalid.out);
        expect(rows.map((e) => e['type']), isNot(contains('assistant_delta')));
        expect(rows.last, containsPair('status', 'failed'));
      }
      schema.writeAsStringSync('not a schema');
      expect((await run(flags)).code, 1);
    },
  );

  test(
    'approval and read-only sandbox refusal exit 2 without writing',
    () async {
      for (final flags in [
        ['--tier', 'safe'],
        ['--tier', 'yolo', '--sandbox', 'read_only'],
      ]) {
        final result = await run([
          'exec',
          '--json',
          ...flags,
          'write new.txt hello',
        ]);
        expect(result.code, 2, reason: result.errors);
        expect(
          events(result.out).map((e) => e['type']),
          isNot(contains('tool_started')),
        );
        expect(events(result.out).last, containsPair('status', 'denied'));
      }
      expect(File('${work.path}/new.txt').existsSync(), isFalse);
    },
  );

  test('questions in exec exit 2 without leaving a pending turn', () async {
    final question = await run(['exec', '--json', 'ask Pick a color']);
    expect(question.code, 2, reason: question.errors);
    expect(question.errors, contains('answerRequired'));
    final continued = await run(['-p', '-c', 'hello']);
    expect(continued.code, 0, reason: continued.errors);
  });

  test(
    'max turn and USD budgets exit 4 and can continue the session',
    () async {
      final turns = await run([
        'exec',
        '--json',
        '--max-turns',
        '1',
        'read note.txt',
      ]);
      expect(turns.code, 4, reason: turns.errors);
      expect(turns.errors, contains('Turn limit'));
      final cost = await run([
        '-p',
        '-c',
        '--json',
        '--budget-usd',
        '0.000001',
        'hello',
      ]);
      expect(cost.code, 4, reason: cost.errors);
      expect(cost.errors, contains('costBudget'));
      expect(
        events(turns.out).first['sessionId'],
        events(cost.out).first['sessionId'],
      );
      final resumed = await run(['-p', '-c', 'hello']);
      expect(resumed.code, 0, reason: resumed.errors);
    },
  );

  test('usage errors use stderr and a JSON error event', () async {
    for (final flags in [
      ['--not-an-option'],
      ['--budget-usd', '-1'],
      ['--sandbox', 'unknown'],
      ['--max-turns', '0'],
      ['--session', ''],
    ]) {
      final result = await run(['-p', '--json', ...flags, 'test']);
      expect(result.code, 1);
      expect(result.errors, startsWith('error: '));
      expect(events(result.out).single, containsPair('type', 'error'));
    }
  });

  test('untrusted and changed project hook files start no commands', () async {
    projectHooks.writeAsStringSync(
      jsonEncode({
        'schemaVersion': 1,
        'hooks': {
          'Stop': [
            {
              'command': '/bin/sh',
              'args': ['-c', 'touch marker'],
            },
          ],
        },
      }),
    );
    const args = ['exec', '--json', '--sandbox', 'danger_full_access', 'hello'];
    final marker = File('${work.path}/marker');
    final before = await run(args);
    expect(before.code, 0);
    expect(before.errors, contains('require trust'));
    expect(marker.existsSync(), isFalse);
    final listed = await run(['hooks', 'list']);
    final fingerprint = RegExp(
      r'[a-f0-9]{64}',
    ).firstMatch(listed.out)!.group(0)!;
    expect((await run(['hooks', 'trust', 'old-fingerprint'])).code, 1);
    expect((await run(['hooks', 'trust', fingerprint])).code, 0);
    expect((await run(args)).code, 0);
    expect(marker.existsSync(), isTrue);
    marker.deleteSync();
    projectHooks.writeAsStringSync('\n', mode: FileMode.append);
    expect((await run(args)).errors, contains('require trust'));
    expect(marker.existsSync(), isFalse);
  }, skip: Platform.isWindows);

  test(
    'command hooks redact stdin and report denied or timed-out commands',
    () async {
      void writeHook(String shell, {int timeout = 5000}) {
        config.writeAsStringSync(
          jsonEncode({
            'schemaVersion': 2,
            'connections': {
              'fixture': {
                'protocol': 'openai',
                'baseUrl': 'https://example.invalid/v1',
                'apiKeyEnv': 'FIXTURE_TOKEN',
              },
            },
            'hooks': {
              'PreToolUse': [
                {
                  'command': '/bin/sh',
                  'args': ['-c', shell],
                  'matcher': 'write_file',
                  'timeoutMs': timeout,
                },
              ],
            },
          }),
        );
      }

      const flags = [
        'exec',
        '--json',
        '--sandbox',
        'danger_full_access',
        '--tier',
        'yolo',
        'write new.txt private-fixture-value',
      ];
      writeHook(
        r'''cat > received.json; test -z "$FIXTURE_TOKEN" &&
printf '%s\n' '{"decision":"deny","message":"Pre approval","reason":"test denial"}' ''',
      );

      final denied = await run(flags);
      expect(denied.code, 2, reason: denied.errors);
      expect(denied.errors, contains('Pre approval'));
      expect(denied.errors, contains('test denial'));
      expect(denied.out, isNot(contains('Pre approval')));
      final received = jsonDecode(
        File('${work.path}/received.json').readAsStringSync(),
      );
      expect(received['arguments']['content'], '[redacted]');
      final target = File('${work.path}/new.txt');
      expect(target.existsSync(), isFalse);
      writeHook('sleep 20; touch late-marker', timeout: 250);
      final timed = await run(flags);
      expect(timed.code, 2, reason: timed.errors);
      expect(timed.errors, contains('timed out'));
      expect(File('${work.path}/late-marker').existsSync(), isFalse);
      expect(target.existsSync(), isFalse);
    },
    skip: Platform.isWindows,
  );

  test('interactive plain mode applies the same PreToolUse denial', () async {
    config.writeAsStringSync(
      jsonEncode({
        'schemaVersion': 2,
        'hooks': {
          'PreToolUse': [
            {
              'command': '/bin/sh',
              'args': ['-c', '''printf '%s\n' '{"decision":"deny"}' '''],
            },
          ],
        },
      }),
    );
    final terminal = TestTerminal([
      ('you> ', 'write new.txt hello'),
      ('you> ', '/exit'),
    ]);
    final host = HarnessHost(terminal, Platform.operatingSystem, {
      'HARNESS_CONFIG': config.path,
      'HARNESS_STORE': '${root.path}/store',
    }, work);
    expect(
      await Harness(
        host,
      ).run(['--plain', '--model', 'scripted:test', '--tier', 'yolo']),
      0,
    );
    expect(File('${work.path}/new.txt').existsSync(), isFalse);
    expect(terminal.writes.join(), contains('denied'));
  }, skip: !Platform.isMacOS);
}
