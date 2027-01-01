import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:flutter_agent_harness/transcript.dart';
import 'package:harness_cli/harness_cli.dart';
import 'package:harness_cli/src/app/providers.dart' show providers;
import 'package:harness_cli/src/app/workspace_info.dart'
    show canonicalStorePath;
import 'package:harness_cli/src/daemon/server.dart' show serveDaemon;
import 'package:harness_cli/src/daemon/transport.dart' show DaemonEndpoint;
import 'package:test/test.dart';

import 'support/cli_terminal.dart';

final class _Answer extends ClientFactory implements ModelClient {
  final String? text;
  const _Answer(this.text);
  const _Answer.unavailable() : text = null;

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
    if (text == null) {
      throw const ModelError('transient', retryAfter: Duration(minutes: 2));
    }
    yield TextDelta(text!);
    yield AttemptCompleted('endTurn', 'answer');
  }
}

final class _SplitAnswer extends _Answer {
  const _SplitAnswer() : super('');

  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    yield TextDelta('prefix private-fi');
    yield TextDelta('xture-value suffix');
    yield AttemptCompleted('endTurn', 'answer');
  }
}

final class _Recovery extends _Answer {
  final bool repair;
  const _Recovery({required this.repair}) : super('Recovered');

  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    final results = history.where((row) => row['role'] == 'tool').toList();
    final step = results.length;
    final (name, arguments) = switch ((repair, step)) {
      (true, 0) => ('read_file', {'path': 'note.txt'}),
      (true, 1 || 3) => (
        'run_command',
        {
          'executable': 'grep',
          'args': ['repaired', 'note.txt'],
        },
      ),
      (true, 2) => (
        'edit_file',
        {
          'path': 'note.txt',
          'oldText': 'readable',
          'newText': 'repaired',
          'expectedVersion': results.first['result']['version'],
        },
      ),
      (false, 0 || 1) => (
        'run_command',
        {
          'executable': 'grep',
          'args': [step == 0 ? 'unmatched' : 'readable', 'note.txt'],
        },
      ),
      _ => ('', <String, dynamic>{}),
    };
    if (name.isEmpty) {
      yield* super.stream(history, schemas, cancel);
    } else {
      yield CallFragment(
        0,
        jsonEncode(arguments),
        name: name,
        id: 'recovery-$step',
      );
      yield AttemptCompleted('toolUse', 'call');
    }
  }
}

final class _ConflictRecovery extends _Answer {
  const _ConflictRecovery() : super('{"updated":true}');

  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    final results = history.where((row) => row['role'] == 'tool').toList();
    final (name, arguments) = switch (results.length) {
      0 => ('write_file', {'path': 'note.txt', 'content': 'updated'}),
      1 => ('read_file', {'path': 'note.txt'}),
      2 => (
        'edit_file',
        {
          'path': 'note.txt',
          'oldText': 'readable',
          'newText': 'updated',
          'expectedVersion': results.last['result']['version'],
        },
      ),
      _ => ('', <String, dynamic>{}),
    };
    if (name.isEmpty) {
      yield* super.stream(history, schemas, cancel);
    } else {
      yield CallFragment(
        0,
        jsonEncode(arguments),
        name: name,
        id: 'conflict-${results.length}',
      );
      yield AttemptCompleted('toolUse', 'call');
    }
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
    bool interruptAfterDelta = false,
    ClientFactory clients = const ClientFactory(),
    String model = 'scripted:test',
    bool viaDaemon = false,
  }) async {
    final terminal = TestTerminal([
      if (interruptAfterDelta) ('"type":"assistant_delta"', '<interrupt>'),
    ]);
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
    if (viaDaemon) {
      final store = canonicalStorePath(Directory('${root.path}/store'));
      final endpoint = DaemonEndpoint(store);
      final running = serveDaemon(store, host);
      addTearDown(() async {
        final control = endpoint.connect();
        try {
          await control?.call('daemon.stop');
        } finally {
          control?.close();
          await running;
        }
      });
      final ready = Stopwatch()..start();
      while (!endpoint.file('daemon.json').existsSync()) {
        if (ready.elapsed > const Duration(seconds: 10)) {
          fail('Daemon did not publish its endpoint.');
        }
        await Future.any([
          running,
          Future<void>.delayed(const Duration(milliseconds: 20)),
        ]);
      }
      final control = await endpoint.ensureRunning(start: false);
      control.close();
    }
    final code = await Harness(
      host,
      daemon: viaDaemon,
    ).run(['--model', model, ...args]);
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

  Transcript recorded(String sessionId) =>
      SessionStore(Directory('${root.path}/store'))
          .list()
          .map((dir) => Transcript.fold(Session.history(dir)))
          .singleWhere((state) => state.events.first['sessionId'] == sessionId);

  test(
    'daemon exec dispatches named roles with independent wire settings and rates',
    () async {
      void git(List<String> args) {
        final result = Process.runSync(
          'git',
          args,
          workingDirectory: work.path,
        );
        expect(result.exitCode, 0, reason: result.stderr.toString());
      }

      git(['init', '-q']);
      git(['add', 'note.txt']);
      git([
        '-c',
        'user.name=Fixture',
        '-c',
        'user.email=fixture@localhost',
        '-c',
        'core.hooksPath=/dev/null',
        'commit',
        '--no-gpg-sign',
        '-qm',
        'fixture',
      ]);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final bodies = <Json>[];
      final dispatchTimes = <int>[], childTimes = <int>[];
      final childResults = <String, Map<String, Json>>{};
      final watch = Stopwatch()..start();
      var parentRequests = 0;
      server.listen((request) async {
        final body =
            jsonDecode(await utf8.decoder.bind(request).join()) as Json;
        bodies.add(body);
        final model = body['model'] as String;
        final parent = model == 'parent';
        final results = {
          for (final message in (body['messages'] as List).cast<Json>())
            if (message['role'] == 'tool')
              message['tool_call_id'] as String:
                  jsonDecode(message['content'] as String) as Json,
        };
        if (!parent && results.isNotEmpty) childResults[model] = results;
        if (!parent && results.isEmpty)
          childTimes.add(watch.elapsedMicroseconds);
        final next = parent ? parentRequests++ : 3;
        final calls = !parent && results.isEmpty
            ? [
                for (final name in ['read_file', 'list_dir'])
                  {
                    'id': '$model-$name',
                    'type': 'function',
                    'function': {
                      'name': name,
                      'arguments': jsonEncode({
                        if (name == 'read_file') 'path': 'note.txt',
                      }),
                    },
                  },
              ]
            : next >= 3
            ? null
            : [
                {
                  'id': 'dispatch-$next',
                  'type': 'function',
                  'function': {
                    'name': 'task_dispatch',
                    'arguments': jsonEncode({
                      'target':
                          'subagent:${['digest', 'audit', 'premium'][next]}',
                      'title': 'Job $next',
                      'prompt': 'Inspect fixture $next',
                      'workspaceMode': next == 1
                          ? 'worktree'
                          : 'inherit_readonly',
                      'permissionMode': 'bypassPermissions',
                      'wait': true,
                    }),
                  },
                },
              ];
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'model': body['model'],
            'choices': [
              {
                'index': 0,
                'message': {
                  'role': 'assistant',
                  if (calls != null) 'tool_calls': calls else 'content': 'done',
                },
                'finish_reason': calls == null ? 'stop' : 'tool_calls',
              },
            ],
            'usage': {'prompt_tokens': 11, 'completion_tokens': 7},
          }),
        );
        if (next < 2) dispatchTimes.add(watch.elapsedMicroseconds);
        await request.response.close();
      });
      Json rates(int input, int output, int reserve) => {
        'maxOutputTokens': reserve,
        'prices': {
          'currency': 'USD',
          'inputPerMillion': input,
          'outputPerMillion': output,
        },
      };
      config.writeAsStringSync(
        jsonEncode({
          'schemaVersion': 2,
          'connections': {
            'loopback': {
              'protocol': 'openai',
              'baseUrl': 'http://127.0.0.1:${server.port}/v1',
              'apiKeyEnv': 'FIXTURE_TOKEN',
              'discovery': 'off',
            },
          },
          'models': {
            'loopback/parent': rates(1, 1, 128),
            'loopback/small': rates(2, 3, 96),
            'loopback/large': rates(11, 17, 192),
            'loopback/expensive': rates(500000, 500000, 64),
          },
          'aliases': {
            'large': {'model': 'loopback/large'},
          },
          'subagentRoles': {
            'digest': {
              'model': 'loopback/small',
              'description': 'Summarize the source',
              'instructions': 'Return the summary evidence.',
              'thinkingLevel': 'low',
              'tools': [
                'read_file',
                'run_command',
                'skill_activate',
                'mcp__fixture__read',
                'host_fixture',
              ],
            },
            'audit': {
              'model': 'large',
              'instructions': 'Return the audit evidence.',
              'thinkingLevel': 'high',
              'tools': [],
            },
            'premium': {
              'model': 'loopback/expensive',
              'instructions': 'Review the source.',
            },
          },
        }),
      );
      final result = await run(
        ['exec', '--json', '--no-sandbox', '--budget-usd', '0.1', 'Inspect'],
        model: 'loopback/parent',
        viaDaemon: true,
      );
      expect(result.code, 0, reason: '${result.out}\n${result.errors}');
      expect(bodies.map((body) => body['model']), [
        'parent',
        'small',
        'small',
        'parent',
        'large',
        'large',
        'parent',
        'parent',
      ]);
      expect(parentRequests, 4);
      String system(Json body) =>
          (body['messages'] as List).first['content'] as String;
      expect(
        bodies.where((body) => body['model'] == 'parent').map(system).toSet(),
        {system(bodies.first)},
      );
      expect(bodies.first.containsKey('reasoning_effort'), isFalse);
      final parentTools = (bodies.first['tools'] as List).cast<Json>();
      final dispatch = parentTools.singleWhere(
        (tool) => tool['function']['name'] == 'task_dispatch',
      );
      final offered =
          dispatch['function']['parameters']['properties']['target']['description'];
      expect(
        offered,
        allOf(
          contains('subagent:digest - Summarize the source'),
          contains('subagent:audit'),
        ),
      );
      for (final (model, brief, effort, reserve, offeredTools) in [
        ('small', 'Return the summary evidence.', 'low', 96, ['read_file']),
        ('large', 'Return the audit evidence.', 'high', 192, <String>[]),
      ]) {
        for (final body in bodies.where((row) => row['model'] == model)) {
          expect(system(body), brief);
          expect(body['reasoning_effort'], effort);
          expect(body['max_tokens'], reserve);
          expect([
            for (final tool in (body['tools'] as List? ?? []))
              tool['function']['name'],
          ], offeredTools);
        }
      }
      expect(
        childResults['small']?['small-read_file'],
        containsPair('content', 'readable'),
      );
      for (final (model, name) in [
        ('small', 'list_dir'),
        ('large', 'read_file'),
        ('large', 'list_dir'),
      ]) {
        expect(childResults[model]?['$model-$name'], {'status': 'unavailable'});
      }
      final tasks =
          jsonDecode(
                File('${root.path}/store/tasks/index.json').readAsStringSync(),
              )['tasks']
              as List;
      expect(tasks.where((task) => task['state'] == 'succeeded'), hasLength(2));
      final audit = tasks.singleWhere(
        (task) => task['target'] == 'subagent:audit',
      );
      expect(audit['workspaceMode'], 'worktree');
      expect(audit['permissionMode'], 'default');
      expect(audit['artifacts']['changedFiles'], isEmpty);
      expect(File('${work.path}/note.txt').readAsStringSync(), 'readable');
      expect(
        tasks.singleWhere(
          (task) => task['target'] == 'subagent:premium',
        )['reason'],
        'costBudget',
      );
      final evidence = Directory(
        '${root.path}/store/tasks/budgets',
      ).listSync().whereType<File>().single.readAsStringSync();
      final reservations = events(evidence)
          .where((row) => row['originScope']?.startsWith('task:') == true)
          .toList();
      expect(reservations, hasLength(4));
      final settlements = events(
        evidence,
      ).where((row) => row['type'] == 'budgetSettled').toList();
      for (final (index, input, output, reserve, actual) in [
        (0, 2, 3, 96, 43),
        (1, 2, 3, 96, 43),
        (2, 11, 17, 192, 240),
        (3, 11, 17, 192, 240),
      ]) {
        final claim = reservations[index];
        expect(
          claim['costMicros'],
          (claim['tokens'] - reserve) * input + reserve * output,
        );
        expect(
          settlements.singleWhere(
            (row) => row['reservationId'] == claim['reservationId'],
          )['actual']['costMicros'],
          actual,
        );
      }
      expect(
        result.out + evidence + jsonEncode(tasks),
        isNot(contains('private-fixture-value')),
      );
      print(
        'Loopback dispatch-to-request latency in microseconds was '
        '${childTimes[0] - dispatchTimes[0]}, ${childTimes[1] - dispatchTimes[1]}',
      );
    },
    skip: Platform.isWindows || !providers.containsKey('openai'),
  );

  test('explicit prompt mode treats command names as prompt text', () async {
    for (final prompt in ['task', 'tasks', 'schedule', 'daemon', 'exec']) {
      final result = await run(['--local', '-p', '--', prompt]);
      expect(result.code, 0, reason: result.errors);
      expect(result.out, contains('You said: $prompt'));
    }
  });

  test('exec rejects invalid trusted subagent role settings', () async {
    const role = {
      'model': 'missing/model',
      'instructions': 'Check the source.',
    };
    for (final (name, settings, message) in [
      ('coder', role, 'Invalid subagentRoles entry.'),
      (
        'audit',
        {...role, 'thinkingLevel': 'maximum'},
        'Invalid subagentRoles entry.',
      ),
      (
        'audit',
        {...role, 'endpoint': 'http://127.0.0.1'},
        'Invalid subagentRoles entry.',
      ),
      for (final invalid in [
        null,
        'read_file',
        ['read_file', 1],
        ['read_*'],
        ['read_file\n'],
        [''],
      ])
        ('audit', {...role, 'tools': invalid}, 'Invalid subagentRoles entry.'),
      ('audit', role, 'Unknown model in subagentRoles.'),
    ]) {
      config.writeAsStringSync(
        jsonEncode({
          'schemaVersion': 2,
          'subagentRoles': {name: settings},
        }),
      );
      final result = await run(['exec', '--json', '--no-sandbox', 'Inspect']);
      expect(result.code, 1);
      expect(result.out, contains(message));
    }
  });

  test(
    'schedule add rejects unsupported execution options before startup',
    () async {
      for (final (flag, value) in [
        ('--budget-usd', 'invalid'),
        ('--budget-usd', '0.05'),
        ('--max-turns', '1'),
        ('--schema', 'schema.json'),
        ('--sandbox', 'read_only'),
        ('--permission-mode', 'default'),
        ('--image', 'photo.png'),
        ('--session', 'another-session'),
      ]) {
        final result = await run([
          'schedule',
          'add',
          '--every',
          '1',
          '--max-runs',
          '1',
          flag,
          value,
          'hello',
        ]);
        expect(result.code, 1);
        expect(
          result.errors,
          contains('Unsupported schedule add option: $flag.'),
        );
        expect(Directory('${root.path}/store').existsSync(), false);
      }
    },
  );

  test(
    'a transient provider failure finishes the turn and allows -c',
    () async {
      final failed = await run([
        'exec',
        '--json',
        'test',
      ], clients: const _Answer.unavailable());
      expect(failed.code, 1);
      final rows = events(failed.out);
      expect(rows.last, containsPair('status', 'failed'));
      final session = recorded(rows.first['sessionId']);
      expect(session.pause, isNull);
      expect(
        session.finishes[rows.last['turnId']],
        containsPair('reason', 'providerUnavailable'),
      );
      final continued = await run(['-p', '-c', 'hello']);
      expect(continued.code, 0, reason: continued.errors);
      expect(continued.out, 'You said: hello\n');
    },
  );

  test('global options before exec preserve the JSON error event', () async {
    final result = await run(['exec', '--json', '--typo']);
    expect(result.code, 1);
    expect(events(result.out).single, containsPair('type', 'error'));
    expect(result.errors, contains('Unknown option'));
  });

  test(
    'a repaired file conflict preserves the structured successful answer',
    () async {
      final schema = File('${root.path}/schema.json')
        ..writeAsStringSync('{"type":"object"}');
      final recovered = await run([
        'exec',
        '--json',
        '--permission-mode',
        'bypassPermissions',
        '--schema',
        schema.path,
        'update',
      ], clients: const _ConflictRecovery());
      expect(recovered.code, 0, reason: recovered.errors);
      final rows = events(recovered.out);
      expect(
        rows
            .where((row) => row['type'] == 'tool_finished')
            .map((row) => row['status']),
        ['conflict', 'ok', 'ok'],
      );
      expect(rows.last['answer'], {'updated': true});
      expect(File('${work.path}/note.txt').readAsStringSync(), 'updated');
      expect(
        recorded(rows.first['sessionId']).finishes[rows.last['turnId']],
        containsPair('status', 'completed'),
      );
    },
  );

  test(
    'out-of-range JSON numbers produce a durable validation failure',
    () async {
      final schema = File('${root.path}/schema.json')
        ..writeAsStringSync('{"type":"number"}');
      final failed = await run([
        'exec',
        '--json',
        '--schema',
        schema.path,
        'number',
      ], clients: const _Answer('1e400'));
      expect(failed.code, 1);
      expect(failed.errors, contains('finite JSON numbers'));
      final rows = events(failed.out);
      final finish = recorded(
        rows.first['sessionId'],
      ).finishes[rows.last['turnId']];
      expect(finish, containsPair('status', 'failed'));
      expect(finish, containsPair('reason', 'answerValidation'));
    },
  );

  test('cancelled turns reach Stop and final Notification once', () async {
    final observe = {
      'command': '/bin/sh',
      'args': [
        '-c',
        r'''
if grep -q '"status":"cancelled"'; then
  printf '%s\n' '{"message":"observed cancellation"}'
fi
''',
      ],
    };
    config.writeAsStringSync(
      jsonEncode({
        'schemaVersion': 2,
        'hooks': {
          'Stop': [observe],
          'Notification': [observe],
        },
      }),
    );
    final result = await run([
      'exec',
      '--json',
      '--no-sandbox',
      'stream 300 slow',
    ], interruptAfterDelta: true);
    expect(result.code, 3, reason: result.errors);
    expect(events(result.out).last, containsPair('status', 'cancelled'));
    expect(
      'Stop: observed cancellation'.allMatches(result.errors),
      hasLength(1),
    );
    expect(
      'Notification: observed cancellation'.allMatches(result.errors),
      hasLength(1),
    );
  }, skip: Platform.isWindows);

  test('both output modes redact a credential spanning model deltas', () async {
    config.writeAsStringSync(
      jsonEncode({
        'schemaVersion': 2,
        'connections': {
          'fixture': {
            'protocol': providers.keys.first,
            'baseUrl': 'https://example.invalid/v1',
            'apiKeyEnv': 'FIXTURE_TOKEN',
          },
        },
      }),
    );
    final json = await run([
      'exec',
      '--json',
      'answer',
    ], clients: const _SplitAnswer());
    expect(json.code, 0);
    final rows = events(json.out);
    expect(
      rows
          .where((e) => e['type'] == 'assistant_delta')
          .map((e) => e['text'])
          .join(),
      'prefix [redacted] suffix',
    );
    expect(rows.last['answer'], 'prefix [redacted] suffix');
    final plain = await run(['exec', 'answer'], clients: const _SplitAnswer());
    expect(plain.code, 0);
    expect(plain.out, 'prefix [redacted] suffix\n');
  });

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
        final finish = recorded(
          rows.first['sessionId'],
        ).finishes[rows.last['turnId']]!;
        expect(finish, containsPair('status', 'failed'));
        expect(finish, containsPair('reason', 'answerValidation'));
        expect(finish, isNot(contains('answer')));
      }
      schema.writeAsStringSync('not a schema');
      expect((await run(flags)).code, 1);
    },
  );

  test(
    'exec enforces numeric bounds and formats inside modern branches',
    () async {
      final schema = File('${root.path}/schema.json');
      final flags = ['exec', '--json', '--schema', schema.path, 'answer'];
      for (final (spec, value, valid) in [
        ({'minimum': 10, 'exclusiveMinimum': 0}, '5', false),
        (
          {
            r'$schema': 'https://json-schema.org/draft/2020-12/schema',
            'anyOf': [
              {'type': 'string', 'format': 'email'},
              {'type': 'null'},
            ],
          },
          '"invalid"',
          false,
        ),
        ({'multipleOf': 0.1}, '0.3', true),
        ({'multipleOf': 0.1}, '0.30000000000000001', false),
        ({'multipleOf': 0.1}, '1e-400', false),
        ({'const': 1000000000000000128}, '1000000000000000100.0', false),
        ({'maximum': 1000000000000000100}, '1000000000000000128.0', false),
      ]) {
        schema.writeAsStringSync(jsonEncode(spec));
        final result = await run(flags, clients: _Answer(value));
        expect(result.code, valid ? 0 : 1, reason: result.errors);
        final rows = events(result.out);
        if (valid) {
          expect(rows.last['answer'], 0.3);
        } else {
          expect(rows.last, isNot(contains('answer')));
          expect(
            rows.map((row) => row['type']),
            isNot(contains('assistant_delta')),
          );
        }
      }
    },
  );

  test(
    'exec retains exact integral doubles in JSON output and the journal',
    () async {
      final schema = File('${root.path}/schema.json')
        ..writeAsStringSync(
          '{"properties":{"values":{"prefixItems":[{"const":1000000000000000128},'
          '{"type":"number"}]}},"\$schema":"https://json-schema.org/draft/2020-12/schema"}',
        );
      const answer = '{"values":[1000000000000000128.0,9223372036854775808.0]}';
      final result = await run([
        'exec',
        '--json',
        '--schema',
        schema.path,
        'answer',
      ], clients: const _Answer(answer));
      expect(result.code, 0, reason: result.errors);
      final rows = events(result.out);
      final finalAnswer = rows.last['answer'] as Json;
      final values = finalAnswer['values'] as List;
      expect(BigInt.from(values[0] as num), BigInt.from(1000000000000000128));
      expect(BigInt.from(values[1] as num), BigInt.one << 63);
      expect(result.out, contains('"answer":$answer'));
      expect(
        recorded(
          rows.first['sessionId'],
        ).finishes[rows.last['turnId']]?['answer'],
        answer,
      );
    },
  );

  test('default approval and plan refusal exit 2 without writing', () async {
    for (final flags in [
      ['--permission-mode', 'default'],
      ['--permission-mode', 'plan', '--sandbox'],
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
  });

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
      ['--sandbox', '--no-sandbox'],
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
    const args = ['exec', '--json', '--no-sandbox', 'hello'];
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
                'protocol': providers.keys.first,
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
        '--no-sandbox',
        '--permission-mode',
        'bypassPermissions',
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

  test(
    'a rewritten tool path is visible to the model live and on replay',
    () async {
      config.writeAsStringSync(
        jsonEncode({
          'schemaVersion': 2,
          'hooks': {
            'PreToolUse': [
              {
                'matcher': 'write_file',
                'command': '/bin/sh',
                'args': [
                  '-c',
                  '''printf '%s\n' '{"decision":"modify","arguments":{"path":"actual.txt","content":"changed"}}' ''',
                ],
              },
            ],
            'PostToolUse': [
              {
                'command': '/bin/sh',
                'args': ['-c', 'echo ordinary-command-output'],
              },
            ],
          },
        }),
      );
      final result = await run([
        'exec',
        '--json',
        '--no-sandbox',
        '--permission-mode',
        'bypassPermissions',
        'write requested.txt original',
      ]);
      expect(result.code, 0, reason: result.errors);
      expect(result.errors, isEmpty);
      expect(result.out, isNot(contains('ordinary-command-output')));
      final rows = events(result.out);
      expect(rows.last['answer'], 'Wrote actual.txt');
      expect(File('${work.path}/requested.txt').existsSync(), isFalse);
      expect(File('${work.path}/actual.txt').readAsStringSync(), 'changed');
      final history = recorded(rows.first['sessionId']).modelHistory();
      final tool = history.singleWhere((entry) => entry['role'] == 'tool');
      expect(tool['arguments']['path'], 'requested.txt');
      expect(tool['result']['hookModifiedArguments']['path'], 'actual.txt');
    },
    skip: Platform.isWindows,
  );

  for (final repair in [false, true]) {
    test(
      repair
          ? 'passes after a failed check and repair'
          : 'passes after a search with no matches',
      () async {
        final result = await run([
          'exec',
          '--json',
          '--no-sandbox',
          '--permission-mode',
          'bypassPermissions',
          'recover',
        ], clients: _Recovery(repair: repair));
        expect(result.code, 0, reason: result.errors);
        final rows = events(result.out);
        expect(
          rows
              .where(
                (e) =>
                    e['type'] == 'tool_finished' && e['name'] == 'run_command',
              )
              .map((e) => e['toolExitCode']),
          [1, 0],
        );
        expect(rows.last, containsPair('status', 'completed'));
        if (repair)
          expect(File('${work.path}/note.txt').readAsStringSync(), 'repaired');
      },
      skip: Platform.isWindows,
    );
  }

  test(
    'read-only hook uses scratch and Stop receives schema failure',
    () async {
      config.writeAsStringSync(
        jsonEncode({
          'schemaVersion': 2,
          'hooks': {
            'Stop': [
              {
                'command': '/bin/sh',
                'args': [
                  '-c',
                  r'''
test "$HOME" != "$PWD" && cat > "$TMPDIR/event" &&
! cat "$TMPDIR/../runner/status.ready" >/dev/null 2>&1 &&
grep -q '"status":"failed"' "$TMPDIR/event" &&
printf '%s\n' '{"message":"Stop saw failure in scratch"}'
''',
                ],
              },
            ],
          },
        }),
      );
      final schema = File('${root.path}/schema.json')
        ..writeAsStringSync('{"type":"object"}');
      final result = await run([
        'exec',
        '--json',
        '--schema',
        schema.path,
        '--sandbox',
        'hello',
      ]);
      expect(result.code, 1);
      expect(result.errors, contains('Stop saw failure in scratch'));
      expect(result.errors, isNot(contains('Stop failed')));
      expect(File('${work.path}/event').existsSync(), isFalse);
    },
    skip: !Platform.isMacOS,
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
      await Harness(host).run([
        '--plain',
        '--model',
        'scripted:test',
        '--permission-mode',
        'bypassPermissions',
      ]),
      0,
    );
    expect(File('${work.path}/new.txt').existsSync(), isFalse);
    expect(terminal.writes.join(), contains('denied'));
  }, skip: !Platform.isMacOS);
}
