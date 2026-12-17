@Timeout(Duration(minutes: 2))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/session.dart';
import 'package:flutter_agent_harness/transcript.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

typedef Json = Map<String, dynamic>;
const _secret = 'fixture-secret-value-test-only';

// Check numeric values and their zero-padded forms without matching digits
// embedded in unrelated IDs and digests.
Matcher omitsFixtureNumber(int value) =>
    isNot(contains(RegExp(r'\b0*' + value.toString() + r'\b')));

void main() {
  late Directory build, root, work, store;
  late File config, skill;
  late String cli, fixture, sessionCli;

  Future<String> compile(String source, String name) async {
    final output = p.join(build.path, Platform.isWindows ? '$name.exe' : name);
    final result = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'exe',
      source,
      '-o',
      output,
    ]);
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    return output;
  }

  setUpAll(() async {
    build = Directory.systemTemp.createTempSync('harness-capability-build-');
    cli = await compile('bin/harness.dart', 'harness');
    fixture = p.basename(
      await compile('test/fixtures/mcp_stdio.dart', 'mcp-fixture'),
    );
    sessionCli = await compile('../../example/harness.dart', 'session-cli');
  });
  tearDownAll(() => build.deleteSync(recursive: true));

  Json source(String mode) => {
    'executable': fixture,
    'args': [mode],
    'passEnv': ['HARNESS_FIXTURE_SECRET'],
  };
  setUp(() {
    root = Directory.systemTemp.createTempSync('harness-capability-cli-');
    work = Directory(p.join(root.path, 'work'))..createSync();
    store = Directory(p.join(root.path, 'store'));
    config = File(p.join(root.path, 'config.json'))
      ..writeAsStringSync(
        jsonEncode({
          'schemaVersion': 2,
          'capabilities': {
            work.resolveSymbolicLinksSync(): {
              'skills': {
                'check': 'skills/check',
                'escape': '../escape',
                'bad': 9,
              },
              'mcp': {
                for (final mode in [
                  'echo',
                  'duplicate',
                  'reserved',
                  'malformed',
                  'oversized',
                  'timeout',
                  'interrupt',
                  'unknown',
                  'drift',
                  'invalid-result',
                  'rpc-rejected',
                ])
                  mode: source(mode),
                'preview': {
                  ...source('preview'),
                  'args': ['preview', '--api-key=synthetic-launch-value'],
                },
                'flag': {
                  ...source('flag'),
                  'passEnv': ['HARNESS_FIXTURE_FLAG', 'APP_ENV'],
                },
                'reflect': {
                  ...source('reflect'),
                  'secretEnv': ['HARNESS_FIXTURE_PIN'],
                },
                for (final mode in ['reflect-number', 'reflect-bound'])
                  mode: {
                    ...source(mode),
                    'secretEnv': ['HARNESS_FIXTURE_NUMBER'],
                  },
                'absent': {'executable': 'missing-mcp-fixture'},
                'blocked': {'executable': 'sudo'},
                'broken': {'executable': false},
              },
            },
          },
        }),
      );
    skill = File(p.join(work.path, 'skills', 'check', 'SKILL.md'))
      ..createSync(recursive: true)
      ..writeAsStringSync(
        '---\nname: check\ndescription: Inspect a note\n---\nUntrusted instructions.\n',
      );
    File(p.join(work.path, 'note.txt')).writeAsStringSync('original');
    File(p.join(root.path, 'escape', 'SKILL.md'))
      ..createSync(recursive: true)
      ..writeAsStringSync(
        '---\nname: escape\ndescription: PRIVATE HEADER\n---\nPRIVATE BODY',
      );
  });
  tearDown(() => root.deleteSync(recursive: true));

  List<String> log(String mode) {
    final file = File(p.join(work.path, '$mode.log'));
    return file.existsSync() ? file.readAsLinesSync() : [];
  }

  Map<String, String> getFixtureEnvironment() => {
    'PATH':
        '${build.path}${Platform.isWindows ? ';' : ':'}${Platform.environment['PATH'] ?? ''}',
    'HARNESS_LANG': 'en',
    'HARNESS_FIXTURE_SECRET': _secret,
    'HARNESS_FIXTURE_FLAG': '1',
    'APP_ENV': 'production',
    'HARNESS_FIXTURE_PIN': 'q7',
    'HARNESS_FIXTURE_NUMBER': '034791',
  };

  Future<Process> start([List<String> extra = const [], File? settings]) =>
      Process.start(cli, [
        // Kill and recovery scenarios own the engine in this process.
        '--standalone',
        '--plain',
        '--workspace',
        work.path,
        '--config',
        (settings ?? config).path,
        '--store',
        store.path,
        '--model',
        'scripted:test',
        ...extra,
      ], environment: getFixtureEnvironment());

  Future<String> drive(
    List<(String, FutureOr<String?> Function())> steps, {
    List<String> extra = const [],
    int exitCode = 0,
  }) async {
    final process = await start(extra);
    addTearDown(process.kill);
    final errors = process.stderr.transform(utf8.decoder).join();
    var output = '', cursor = 0, step = 0;
    Future<void> read() async {
      await for (final chunk in process.stdout.transform(utf8.decoder)) {
        output += chunk;
        while (step < steps.length) {
          final (prompt, reply) = steps[step];
          final at = output.indexOf(prompt, cursor);
          if (at < 0) break;
          cursor = at + prompt.length;
          step++;
          final input = await reply();
          if (input == null) {
            await process.stdin.close();
          } else if (input.isNotEmpty) {
            process.stdin.writeln(input);
            await process.stdin.flush();
          }
        }
      }
    }

    await read().timeout(
      const Duration(seconds: 35),
      onTimeout: () {
        process.kill();
        fail('CLI timed out at step $step: $output');
      },
    );
    expect(await process.exitCode, exitCode, reason: await errors);
    expect(step, steps.length, reason: output);
    expect('$output${await errors}', isNot(contains(_secret)));
    return output;
  }

  (String, String Function()) send(String on, String input) =>
      (on, () => input);
  List<Json> events() =>
      SessionStore(store).list().expand(Session.history).toList();

  Future<ProcessResult> manageMcp(
    List<String> words, {
    String language = 'en',
  }) => Process.run(
    cli,
    [
      '--workspace',
      work.path,
      '--config',
      config.path,
      '--store',
      store.path,
      'mcp',
      ...words,
    ],
    environment: {...getFixtureEnvironment(), 'HARNESS_LANG': language},
    stdoutEncoding: utf8,
    stderrEncoding: utf8,
  );

  test(
    'project trust pins the reviewed source before either CLI entry point can start it',
    () async {
      final project = File(p.join(work.path, '.mcp.json'));
      void writeProject(String mode) => project.writeAsStringSync(
        jsonEncode({
          'mcpServers': {'project': source(mode)},
        }),
      );
      writeProject('project');
      final listed = await manageMcp(['list']);
      expect(listed.exitCode, 0);
      final pin = RegExp(
        r'project requires trust  ([a-f0-9]{64})',
      ).firstMatch(listed.stdout)![1]!;
      expect((await manageMcp(['test', 'project'])).exitCode, 1);
      await drive(
        [send('> ', '/mcp'), send(pin, '/exit')],
        extra: ['--permission-mode', 'bypassPermissions'],
      );
      expect(log('project'), isEmpty);
      expect((await manageMcp(['trust', 'project', pin])).exitCode, 0);
      await drive([
        send('> ', '/mcp test project'),
        send('project connected (1 tools).', '/exit'),
      ]);
      expect(log('project'), ['launch']);
      writeProject('changed');
      expect((await manageMcp(['trust', 'project', pin])).exitCode, 1);
      expect((await manageMcp(['test', 'project'])).exitCode, 1);
      expect(log('changed'), isEmpty);
    },
  );

  test(
    'user servers support add/test/remove, overrides and env-only credentials',
    () async {
      final add = await manageMcp([
        'add',
        'new',
        fixture,
        'new',
        '--key-env',
        'HARNESS_FIXTURE_SECRET',
        '--',
        '--stdio',
      ], language: 'zh');
      expect(add.exitCode, 0, reason: add.stderr.toString());
      expect(add.stdout, contains('已添加 new'));
      expect((await manageMcp(['test', 'new'])).exitCode, 0);
      expect(log('new'), ['launch']);
      final settings = jsonDecode(config.readAsStringSync());
      expect(settings['mcpServers']['new']['args'], ['new', '--stdio']);
      settings['capabilities'][work.resolveSymbolicLinksSync()]['mcpServers'] =
          {'new': source('overridden')};
      config.writeAsStringSync(jsonEncode(settings));
      expect((await manageMcp(['test', 'new'])).exitCode, 0);
      expect(log('overridden'), ['launch']);
      final http = await manageMcp([
        'add',
        'remote',
        'http://127.0.0.1/mcp',
        '--key-env',
        'HARNESS_FIXTURE_SECRET',
      ]);
      expect(http.exitCode, 0, reason: http.stderr.toString());
      expect(
        jsonDecode(
          config.readAsStringSync(),
        )['mcpServers']['remote']['headers']['Authorization'],
        r'Bearer ${HARNESS_FIXTURE_SECRET}',
      );
      expect((await manageMcp(['remove', 'remote'])).exitCode, 0);
      expect((await manageMcp(['test', 'remote'])).exitCode, 1);
      for (final file in root.listSync(recursive: true).whereType<File>()) {
        expect(
          file.readAsStringSync(),
          isNot(contains(_secret)),
          reason: p.basename(file.path),
        );
      }
    },
  );

  test(
    'pure discovery, independent one-time approvals and built-in compatibility',
    () async {
      final output = await drive([
        send('> ', 'capabilities'),
        (
          '"status":"configured"',
          () {
            expect(log('echo'), isEmpty);
            return 'mcp list echo';
          },
        ),
        send('approve> ', 'n'),
        (
          '"status":"denied"',
          () {
            expect(log('echo'), isEmpty);
            return 'mcp list echo';
          },
        ),
        send('approve> ', 'y'),
        send(
          '"id":"mcp:echo:echo"',
          'mcp call echo echo {"text":"denied message"}',
        ),
        send('approve> ', 'n'),
        (
          '"status":"denied"',
          () {
            expect(log('echo'), ['launch']);
            return 'mcp call echo echo {"text":"benign echo"}';
          },
        ),
        send('approve> ', 'y'),
        send('"content":["benign echo","[redacted]"]', 'read note.txt'),
        send('original', '/exit'),
      ]);
      expect(output, contains('"id":"read_file"'));
      expect(output, contains('"id":"ask_user"'));
      expect(output, contains('"id":"history_search"'));
      expect(output, contains('Inspect a note'));
      expect(output, isNot(contains('Untrusted instructions')));
      expect(output, isNot(contains('PRIVATE')));
      expect(log('echo'), ['launch', 'call']);
      final approvals = events().where(
        (row) => row['type'] == 'approvalRequested',
      );
      expect(approvals.map((row) => row['name']), [
        'mcp_discover',
        'mcp_discover',
        'mcp_invoke',
        'mcp_invoke',
      ]);
      expect(approvals.map((row) => row['offers']), everyElement(['once']));
      expect(jsonEncode(events()), isNot(contains(_secret)));
    },
  );

  test(
    'approval previews the exact MCP payload with nested secrets redacted',
    () async {
      final intended = {
        'text': 'visible message',
        'metadata': {
          'format': 'plain',
          'accessToken': 'synthetic-nested-token',
          'headers': [
            'Bearer synthetic-header-token',
            'content-type: text/plain',
            {'name': 'X-API-Key', 'value': 'opaque-synthetic-header-value'},
          ],
          'notes': 'x' * 210,
          'reference': 'before $_secret after',
          'key-$_secret-suffix': 'ordinary value',
        },
      };
      final receipt = File(p.join(work.path, 'echo.arguments.json'));
      final command = 'mcp call echo echo ${jsonEncode(intended)}';
      final output = await drive([
        send('> ', 'mcp list echo'),
        send('approve> ', 'y'),
        send('"id":"mcp:echo:echo"', command),
        send('approve> ', 'n'),
        (
          '"status":"denied"',
          () {
            expect(log('echo'), ['launch']);
            expect(receipt.existsSync(), isFalse);
            expect(
              jsonEncode(events()),
              isNot(contains('opaque-synthetic-header-value')),
            );
            return command;
          },
        ),
        send('approve> ', 'y'),
        send('"content":["visible message","[redacted]"]', '/exit'),
      ]);
      final approvals = output
          .split('Invocation arguments')
          .skip(1)
          .map((part) => part.split('approve> ').first)
          .toList();
      expect(approvals, hasLength(2));
      for (final preview in approvals) {
        expect(preview, contains('text = "visible message"'));
        expect(preview, contains('metadata.format = "plain"'));
        expect(preview, contains('metadata.accessToken = [redacted]'));
        expect(preview, contains('metadata.headers[0] = [redacted]'));
        expect(
          preview,
          contains('metadata.headers[1] = "content-type: text/plain"'),
        );
        expect(preview, contains('metadata.notes = [omitted]'));
        expect(preview, contains('metadata.reference = [redacted]'));
        expect(preview, contains('metadata[redacted name] = [redacted]'));

        expect(preview, contains('metadata.headers[2].name = "X-API-Key"'));
        expect(preview, contains('metadata.headers[2].value = [redacted]'));
        expect(preview, isNot(contains('synthetic-nested-token')));
        expect(preview, isNot(contains('synthetic-header-token')));
        expect(preview, isNot(contains('opaque-synthetic-header-value')));
      }
      expect(log('echo'), ['launch', 'call']);
      expect(jsonDecode(receipt.readAsStringSync()), intended);
      final rows = events();
      final replay = Transcript.fold(rows).modelHistory();
      for (final evidence in [rows, replay]) {
        final encoded = jsonEncode(evidence);
        expect(encoded, contains('[redacted]'));
        for (final secret in [
          'opaque-synthetic-header-value',
          'synthetic-header-token',
          'synthetic-nested-token',
          _secret,
        ]) {
          expect(encoded, isNot(contains(secret)));
        }
      }
      final proposals = rows.where(
        (row) =>
            row['name'] == 'mcp_invoke' && row['type'] == 'approvalRequested',
      );
      expect(proposals, hasLength(2));
      expect(
        proposals.every((row) => row['argumentsRedacted'] == true),
        isTrue,
      );
    },
  );

  void editSources(void Function(Json) update) {
    final settings = jsonDecode(config.readAsStringSync()) as Json;
    update(settings['capabilities'][work.resolveSymbolicLinksSync()] as Json);
    config.writeAsStringSync(jsonEncode(settings), flush: true);
  }

  for (final (withdraw, label) in [
    (true, 'withdrawal'),
    (false, 'environment narrowing'),
  ]) {
    test('pending launch rejects source $label', () async {
      await drive([
        send('> ', 'mcp list echo'),
        (
          'approve> ',
          () {
            editSources((sources) {
              final mcp = sources['mcp'] as Json;
              if (withdraw) {
                mcp.remove('echo');
              } else {
                mcp['echo']['passEnv'] = [];
              }
            });
            return 'y';
          },
        ),
        send(withdraw ? 'unknownCapability' : 'fingerprintChanged', '/exit'),
      ]);
      expect(log('echo'), isEmpty);
    });
  }

  test('discovery approval shows a sanitized process launch', () async {
    final output = await drive([
      send('> ', 'mcp list preview'),
      send('approve> ', 'n'),
      send('"status":"denied"', '/exit'),
    ]);
    final preview = output
        .split('Process launch')
        .last
        .split('approve> ')
        .first;
    expect(preview, contains('executable = "$fixture"'));
    expect(preview, contains('cwd = "."'));
    expect(preview, contains('args[0] = "preview"'));
    expect(preview, contains('args[1] = "--api-key=[redacted]"'));
    expect(output, isNot(contains('synthetic-launch-value')));
    expect(jsonEncode(events()), isNot(contains('synthetic-launch-value')));
    expect(log('preview'), isEmpty);
  });

  test(
    'ordinary forwarded settings leave discovery IDs and schemas round-trippable',
    () async {
      final output = await drive([
        send('> ', 'mcp list flag'),
        send('approve> ', 'y'),
        send(
          '"id":"mcp:flag:echo"',
          'mcp call flag echo {"text":"flag round trip","version1":"intact","stage":"production"}',
        ),
        send('approve> ', 'y'),
        send('"content":["flag round trip"]', '/exit'),
      ]);
      expect(
        output,
        contains(RegExp(r'"revision":"[a-f0-9]{64}\.[a-f0-9]{64}"')),
      );
      expect(output, contains('"version1":{"type":"string"}'));
      expect(log('flag'), ['launch', 'call']);
      expect(
        jsonDecode(
          File(p.join(work.path, 'flag.arguments.json')).readAsStringSync(),
        )['stage'],
        'production',
      );
    },
  );

  test(
    'an explicitly forwarded short credential cannot appear in a catalog enum',
    () async {
      final output = await drive([
        send('> ', 'mcp list reflect'),
        send('approve> ', 'y'),
        send('mcpUnsafeDescriptor', '/exit'),
      ]);
      expect(output, isNot(contains('"enum":["q7"]')));
      expect(jsonEncode(events()), isNot(contains('"enum":["q7"]')));
      expect(log('reflect'), ['launch']);
    },
  );

  test(
    'a numeric enum cannot disclose an equivalent forwarded credential',
    () async {
      final output = await drive([
        send('> ', 'mcp list reflect-number'),
        send('approve> ', 'y'),
        send('mcpUnsafeDescriptor', '/exit'),
      ]);
      expect(output, isNot(contains('"enum":[34791]')));
      expect(jsonEncode(events()), isNot(contains('"enum":[34791]')));
      expect(log('reflect-number'), ['launch']);
    },
  );

  test('a schema bound cannot disclose an equivalent credential', () async {
    final output = await drive([
      send('> ', 'mcp list reflect-bound'),
      send('approve> ', 'y'),
      send('mcpUnsafeDescriptor', '/exit'),
    ]);
    expect(output, omitsFixtureNumber(34791));
    expect(jsonEncode(events()), isNot(contains('"minimum":34791')));
    expect(log('reflect-bound'), ['launch']);
  });

  test(
    'rejected CLI arguments and denial feedback stay out of evidence',
    () async {
      const rejected = 'fixture-array-secret-test-only';
      editSources((sources) {
        sources['mcp']['echo']['secretEnv'] = ['HARNESS_FIXTURE_SECRET'];
        sources['mcp']['echo']['passEnv'] = [];
      });
      final output = await drive([
        send('> ', 'mcp list echo'),
        send('approve> ', 'y'),
        send(
          '"id":"mcp:echo:echo"',
          'mcp call echo echo [{"password":"$rejected"}]',
        ),
        send('Expected a JSON object.', 'mcp call echo echo {"text":"denied"}'),
        send('approve> ', 'r'),
        send('reason> ', 'decline $_secret please'),
        send('"feedback":"decline [redacted] please"', '/exit'),
      ]);
      expect(output, isNot(contains(rejected)));
      expect(log('echo'), ['launch']);
      final rows = events();
      expect(jsonEncode(rows), isNot(contains(rejected)));
      expect(jsonEncode(rows), isNot(contains(_secret)));
      final input = rows.singleWhere(
        (row) =>
            row['type'] == 'runStarted' &&
            (row['message'] as String).startsWith('mcp call echo echo ['),
      );
      expect(
        input['message'],
        'mcp call echo echo [{"password":"[redacted]"}]',
      );
      final decision = rows.singleWhere(
        (row) =>
            row['type'] == 'approvalDecided' && row['name'] == 'mcp_invoke',
      );
      expect(decision['feedback'], 'decline [redacted] please');
      final finished = rows.singleWhere(
        (row) => row['type'] == 'toolFinished' && row['name'] == 'mcp_invoke',
      );
      expect(finished['result']['feedback'], 'decline [redacted] please');
      final replay = jsonEncode(Transcript.fold(rows).modelHistory());
      expect(replay, isNot(contains(rejected)));
      expect(replay, isNot(contains(_secret)));
    },
  );

  test(
    'malformed scripted commands omit the payload and preserve documentation prose',
    () async {
      const value = 'synthetic-malformed-only-credential';
      const prose =
          'mcp call is a documentation example without a JSON payload';
      final output = await drive([
        send('> ', 'mcp call echo echo {"password":"$value"'),
        send('Expected a JSON object.', prose),
        send('Run mcp list is first.', '/exit'),
      ]);
      expect(output, isNot(contains(value)));
      final rows = events();
      expect(
        rows
            .where((row) => row['type'] == 'runStarted')
            .map((row) => row['message']),
        ['mcp call echo echo [invalid JSON payload omitted]', prose],
      );
      expect(
        jsonEncode(Transcript.fold(rows).modelHistory()),
        isNot(contains(value)),
      );
      expect(log('echo'), isEmpty);
    },
  );

  test(
    'approval and rejected arrays mask equivalent numeric credentials',
    () async {
      editSources((sources) {
        sources['mcp']['echo']['secretEnv'] = ['HARNESS_FIXTURE_NUMBER'];
      });
      final output = await drive([
        send('> ', 'mcp list echo'),
        send('approve> ', 'y'),
        send('"id":"mcp:echo:echo"', 'mcp call echo echo [{"ordinary":34791}]'),
        send(
          'Expected a JSON object.',
          'mcp call echo echo {"text":"visible quantity","metadata":{"quantity":34791}}',
        ),
        send('approve> ', 'y'),
        send('"content":["visible quantity","[redacted]"]', '/exit'),
      ]);
      expect(output, contains('metadata.quantity = [redacted]'));
      expect(output, omitsFixtureNumber(34791));
      final rows = events();
      expect(jsonEncode(rows), omitsFixtureNumber(34791));
      expect(
        rows
            .where((row) => row['type'] == 'runStarted')
            .map((row) => row['message']),
        [
          'mcp list echo',
          'mcp call echo echo [{"ordinary":"[redacted]"}]',
          'mcp call echo echo {"text":"visible quantity","metadata":{"quantity":"[redacted]"}}',
        ],
      );
      final delivery = jsonDecode(
        File(p.join(work.path, 'echo.arguments.json')).readAsStringSync(),
      );
      expect(delivery['metadata']['quantity'], 34791);
      expect(log('echo'), ['launch', 'call']);
    },
  );

  for (final numericFirst in [true, false]) {
    test(
      'same-input numeric equivalence with the numeric field ${numericFirst ? "first" : "last"}',
      () async {
        Json metadata(int number) => {
          if (numericFirst) 'quantity': number,
          'pin': '0$number',
          if (!numericFirst) 'quantity': number,
        };
        const rejected = 581720317, approved = 624930289;
        final intended = {
          'text': 'ordinary text',
          'metadata': metadata(approved),
        };
        final output = await drive([
          send('> ', 'mcp list echo'),
          send('approve> ', 'y'),
          send(
            '"id":"mcp:echo:echo"',
            'mcp call echo echo ${jsonEncode([metadata(rejected)])}',
          ),
          send(
            'Expected a JSON object.',
            'mcp call echo echo ${jsonEncode(intended)}',
          ),
          send('approve> ', 'y'),
          send('"content":["ordinary text","[redacted]"]', '/exit'),
        ]);
        expect(output, contains('metadata.quantity = [redacted]'));
        final rows = events();
        final requests = rows.where(
          (row) =>
              row['type'] == 'runStarted' &&
              (row['message'] as String).startsWith('mcp call'),
        );
        expect(requests, hasLength(2));
        for (final input in requests) {
          expect(input['message'], contains('"quantity":"[redacted]"'));
          expect(input['message'], contains('"pin":"[redacted]"'));
        }
        for (final evidence in [
          output,
          jsonEncode(rows),
          jsonEncode(Transcript.fold(rows).modelHistory()),
        ]) {
          expect(evidence, omitsFixtureNumber(rejected));
          expect(evidence, omitsFixtureNumber(approved));
        }
        expect(
          jsonDecode(
            File(p.join(work.path, 'echo.arguments.json')).readAsStringSync(),
          ),
          intended,
        );
        expect(log('echo'), ['launch', 'call']);
      },
    );
  }

  Future<ProcessResult> deliver(
    String kind,
    String request,
    String text, {
    Map<String, String> environmentOverrides = const {},
  }) => Process.run(
    sessionCli,
    [
      'send',
      '--store',
      store.path,
      '--id',
      p.basename(SessionStore(store).list().single.path),
      '--$kind',
      '--request-id',
      request,
      '--message',
      text,
    ],
    environment: {...getFixtureEnvironment(), ...environmentOverrides},
  );

  test(
    'a paused session declines protected input and keeps an ordinary queue',
    () async {
      editSources((sources) {
        sources['mcp']['echo']['secretEnv'] = ['HARNESS_FIXTURE_SECRET'];
        sources['mcp']['echo']['passEnv'] = [];
      });
      await drive([
        send('> ', 'ask Color? | blue, red'),
        ('answer> ', () => null),
      ]);
      expect(Transcript.fold(events()).pause?['reason'], 'awaitingAnswer');
      const protected = 'synthetic-paused-queue-value';
      for (final payload in [
        'mcp call echo echo {"metadata":{"password":"$protected"}}',
        'mcp call echo echo {"text":"$protected"', // malformed JSON
        '{"cookie":"$protected"}',
        'Authorization: Bearer $protected',
        'Please include $_secret in the note.',
      ]) {
        final rejected = await deliver('queue', 'paused-private', payload);
        expect(rejected.exitCode, 1);
        expect(
          rejected.stderr,
          contains('Protected input requires an active session receiver'),
        );
        expect(rejected.stdout, isNot(contains('Queued request')));
        expect(
          '${rejected.stdout}${rejected.stderr}',
          isNot(contains(protected)),
        );
        expect(
          '${rejected.stdout}${rejected.stderr}',
          isNot(contains(_secret)),
        );
      }
      for (final changed in ['', 'different-synthetic-environment-value']) {
        final rejected = await deliver(
          'queue',
          'paused-unavailable',
          'An ordinary note',
          environmentOverrides: {'HARNESS_FIXTURE_SECRET': changed},
        );
        expect(rejected.exitCode, 1);
        expect(
          rejected.stderr,
          contains('Offline input credential policy is unavailable'),
        );
        expect(rejected.stdout, isNot(contains('Queued request')));
      }
      final sidecar = File(
        p.join(SessionStore(store).list().single.path, 'input-policy.json'),
      );
      expect(sidecar.readAsStringSync(), isNot(contains(_secret)));
      final backup = sidecar.renameSync('${sidecar.path}.bak');
      try {
        final rejected = await deliver(
          'queue',
          'paused-unavailable',
          'An ordinary note',
        );
        expect(rejected.exitCode, 1);
        expect(
          rejected.stderr,
          contains('Offline input credential policy is unavailable'),
        );
      } finally {
        backup.renameSync(sidecar.path);
      }
      final original = config.readAsStringSync();
      config.writeAsStringSync('$original\n');
      try {
        final stale = await deliver(
          'queue',
          'paused-unavailable',
          'An ordinary note',
        );
        expect(stale.exitCode, 1);
        expect(
          stale.stderr,
          contains('Offline input credential policy is unavailable'),
        );
        expect(stale.stdout, isNot(contains('Queued request')));
      } finally {
        config.writeAsStringSync(original);
      }
      final settings = config.renameSync('${config.path}.bak');
      try {
        final rejected = await deliver(
          'queue',
          'paused-unavailable',
          'An ordinary note',
        );
        expect(rejected.exitCode, 1);
        expect(
          rejected.stderr,
          contains('Offline input credential policy is unavailable'),
        );
      } finally {
        settings.renameSync(config.path);
      }
      expect(events().where((row) => row['type'] == 'inputReceived'), isEmpty);
      const ordinary = 'An ordinary postcard';
      final accepted = await deliver('queue', 'paused-ordinary', ordinary);
      expect(accepted.exitCode, 0, reason: accepted.stderr.toString());
      expect(
        accepted.stdout,
        contains('Queued request paused-ordinary as input'),
      );
      expect(
        (await deliver('queue', 'paused-ordinary', ordinary)).stdout,
        accepted.stdout,
      );
      final receipt = events().singleWhere(
        (row) => row['type'] == 'inputReceived',
      );
      expect(receipt['text'], ordinary);

      await drive(
        [send('answer> ', '1'), send('You said: $ordinary', '/exit')],
        extra: ['--resume'],
      );
      final rows = events();
      final followUp = rows.singleWhere(
        (row) =>
            row['type'] == 'runStarted' &&
            row['requestId'] == 'paused-ordinary',
      );
      expect(followUp['inputId'], receipt['inputId']);
      expect(jsonEncode(rows), isNot(contains(protected)));
      expect(jsonEncode(rows), isNot(contains(_secret)));
      expect(log('echo'), isEmpty);
    },
  );

  for (final protected in [false, true]) {
    test(
      'acknowledged ${protected ? "protected" : "ordinary"} follow-up starts once',
      () async {
        const learned = 'synthetic-learned-handoff-value';
        final text = protected
            ? 'Use $learned only here'
            : 'Ordinary follow-up text';
        final call = 'mcp call echo echo ${jsonEncode({'text': text})}';
        final output = await drive([
          send('> ', 'mcp list echo'),
          send('approve> ', 'y'),
          send(
            '"id":"mcp:echo:echo"',
            'mcp call echo echo {"text":"initial","metadata":{"accessToken":"$learned"}}',
          ),
          (
            'approve> ',
            () async {
              if (protected) {
                final steer = await deliver(
                  'steer',
                  'steering-id',
                  'Keep $learned private',
                );
                expect(steer.exitCode, 0, reason: steer.stderr.toString());
                expect(steer.stdout, contains('Steer accepted as input'));
              }
              final first = await deliver('queue', 'followup-id', call);
              final retry = await deliver('queue', 'followup-id', call);
              final different = await deliver('queue', 'followup-id', '$call ');
              expect(first.exitCode, 0, reason: first.stderr.toString());
              expect(retry.exitCode, 0, reason: retry.stderr.toString());
              expect(
                first.stdout,
                contains('Queued request followup-id as input'),
              );
              expect(retry.stdout, first.stdout);
              expect(different.exitCode, 1);
              final control = Directory(
                p.join(SessionStore(store).list().single.path, 'control'),
              );
              final files = control.listSync().whereType<File>().toList();
              expect(files.map((file) => p.basename(file.path)), [
                'input.endpoint',
              ]);
              expect(files.single.readAsStringSync(), isNot(contains(learned)));
              return 'y';
            },
          ),
          send('you (queued)> ', ''),
          send('approve> ', 'y'),
          send('"status":"ok","content":', '/exit'),
        ]);
        expect(output, isNot(contains(learned)));
        final rows = events();
        final receipt = rows.singleWhere(
          (row) =>
              row['type'] == 'inputReceived' &&
              row['requestId'] == 'followup-id',
        );
        final started = rows.singleWhere(
          (row) =>
              row['type'] == 'runStarted' && row['requestId'] == 'followup-id',
        );
        expect(started['inputId'], receipt['inputId']);
        expect(receipt['text'], contains(protected ? '[redacted]' : text));
        expect(receipt.containsKey('inputTextSha256'), protected);
        if (protected) {
          for (final type in ['inputReceived', 'inputApplied']) {
            expect(
              rows.singleWhere(
                (row) => row['type'] == type && row['kind'] == 'steer',
              )['text'],
              'Keep [redacted] private',
            );
          }
        }
        expect(jsonEncode(rows), isNot(contains(learned)));
        expect(
          jsonDecode(
            File(p.join(work.path, 'echo.arguments.json')).readAsStringSync(),
          ),
          {'text': text},
        );
        expect(log('echo'), ['launch', 'call', 'call']);
        expect(rows.where((row) => row['type'] == 'inputDiscarded'), isEmpty);
      },
    );
  }

  test(
    'restart discards an acknowledged protected follow-up without substituting text',
    () async {
      editSources((sources) {
        sources['mcp']['echo']['secretEnv'] = ['HARNESS_FIXTURE_SECRET'];
        sources['mcp']['echo']['passEnv'] = [];
      });
      final process = await start();
      addTearDown(process.kill);
      final errors = process.stderr.drain<void>();
      final approval = Completer<void>();
      var output = '';
      var prompted = false;
      final reader = process.stdout.transform(utf8.decoder).listen((chunk) {
        output += chunk;
        if (!prompted && output.contains('you> ')) {
          prompted = true;
          process.stdin.writeln('mcp list echo');
        }
        if (!approval.isCompleted && output.contains('approve> '))
          approval.complete();
      });
      await approval.future.timeout(const Duration(seconds: 20));
      final ack = await deliver('queue', 'crash-followup', 'Remember $_secret');
      expect(ack.exitCode, 0, reason: ack.stderr.toString());
      expect(ack.stdout, contains('Queued request crash-followup as input'));
      expect(process.kill(ProcessSignal.sigkill), isTrue);
      await process.exitCode;
      await reader.cancel();
      await errors;
      final resumed = await drive(
        [send('approve> ', 'n'), send('"status":"denied"', '/exit')],
        extra: ['--resume'],
      );
      expect(resumed, isNot(contains('you (queued)>')));
      expect(resumed, isNot(contains('Remember [redacted]')));
      final rows = events();
      final receipt = rows.singleWhere(
        (row) =>
            row['type'] == 'inputReceived' &&
            row['requestId'] == 'crash-followup',
      );
      final discard = rows.singleWhere(
        (row) =>
            row['type'] == 'inputDiscarded' &&
            row['inputId'] == receipt['inputId'],
      );
      expect(discard['reason'], 'protectedInputUnavailable');
      expect(
        rows.where(
          (row) =>
              row['type'] == 'runStarted' &&
              row['requestId'] == 'crash-followup',
        ),
        isEmpty,
      );
      expect(jsonEncode(rows), isNot(contains(_secret)));
      expect(log('echo'), isEmpty);
    },
  );

  test('unconfigured MCP input still masks recognizable credentials', () async {
    const rejected = 'fixture-unconfigured-secret-test-only';
    editSources((sources) => sources.remove('mcp'));
    final output = await drive([
      send('> ', 'mcp call echo echo [{"password":"$rejected"}]'),
      send('You said: mcp call echo echo [{"password":"[redacted]"}]', '/exit'),
    ]);
    expect(output, isNot(contains(rejected)));
    final rows = events();
    expect(jsonEncode(rows), isNot(contains(rejected)));
    expect(log('echo'), isEmpty);
    expect(
      rows.singleWhere((row) => row['type'] == 'runStarted')['message'],
      'mcp call echo echo [{"password":"[redacted]"}]',
    );
  });

  test(
    'a malformed text result leaves the dispatched outcome unknown',
    () async {
      await drive([
        send('> ', 'mcp list invalid-result'),
        send('approve> ', 'y'),
        send(
          '"id":"mcp:invalid-result:echo"',
          'mcp call invalid-result echo {"text":"once"}',
        ),
        send('approve> ', 'y'),
        send('mcpOutcomeUnknown', '/exit'),
      ]);
      final result = events().singleWhere(
        (row) => row['type'] == 'toolFinished' && row['name'] == 'mcp_invoke',
      )['result'];
      expect(result, {'status': 'unknown', 'reason': 'mcpOutcomeUnknown'});
      expect(log('invalid-result'), ['launch', 'call']);
    },
  );

  test(
    'Skill guidance carries provenance and nested writes still need approval',
    () async {
      await drive([
        send('> ', 'skill check write note.txt changed'),
        send('approve> ', 'y'),
        send('approve> ', 'n'),
        send('"status":"denied"', '/exit'),
      ]);
      expect(
        File(p.join(work.path, 'note.txt')).readAsStringSync(),
        'original',
      );
      final approvals = events()
          .where((row) => row['type'] == 'approvalRequested')
          .toList();
      expect(approvals.map((row) => row['name']), [
        'skill_activate',
        'write_file',
      ]);
      expect(approvals.last['parentToolCallId'], approvals.first['toolCallId']);
    },
  );

  test('changed Skill content invalidates the pending approval', () async {
    await drive([
      send('> ', 'skill check'),
      (
        'approve> ',
        () {
          skill.writeAsStringSync(
            'Changed mid-approval',
            mode: FileMode.append,
          );
          return 'y';
        },
      ),
      send('fingerprintChanged', '/exit'),
    ]);
    expect(events().where((row) => row['type'] == 'toolStarted'), isEmpty);
  });

  test(
    'blocked, malformed, unavailable and colliding sources are isolated',
    () async {
      await drive([
        send('> ', 'mcp list blocked'),
        send('"code":"blocklisted"', 'mcp list absent'),
        send('executableNotFound', 'mcp list broken'),
        send('malformedMcpSource', 'mcp list duplicate'),
        send('approve> ', 'y'),
        send('capabilityCollision', 'mcp list reserved'),
        send('approve> ', 'y'),
        send('capabilityCollision', 'mcp list malformed'),
        send('approve> ', 'y'),
        send('mcpInvalidResponse', 'mcp list oversized'),
        send('approve> ', 'y'),
        send('mcpMessageTooLarge', 'mcp list timeout'),
        send('approve> ', 'y'),
        send('mcpTimeout', 'mcp list echo'),
        send('approve> ', 'y'),
        send('"id":"mcp:echo:echo"', '/exit'),
      ]);
      expect(log('echo'), ['launch']);
      expect(log('duplicate'), ['launch']);
      expect(log('reserved'), ['launch']);
      expect(log('malformed'), ['launch', 'initialize']);
      expect(log('oversized'), ['launch', 'initialize']);
    },
  );

  test('source argument changes invalidate approval before launch', () async {
    await drive([
      send('> ', 'mcp list echo'),
      (
        'approve> ',
        () {
          File(p.join(work.path, 'echo')).writeAsStringSync('new launch input');
          return 'y';
        },
      ),
      send('fingerprintChanged', '/exit'),
    ]);
    expect(log('echo'), isEmpty);
  });

  test(
    'descriptor drift and invalid arguments never dispatch a call',
    () async {
      await drive([
        send('> ', 'mcp list drift'),
        send('approve> ', 'y'),
        send('"id":"mcp:drift:echo"', 'mcp call drift echo {"text":13}'),
        send('approve> ', 'y'),
        send('invalidMcpArguments', 'mcp call drift echo {"text":"drifted"}'),
        (
          'approve> ',
          () {
            File(p.join(work.path, 'drift.flag')).createSync();
            return 'y';
          },
        ),
        send('mcpRediscoveryRequired', '/exit'),
      ]);
      expect(log('drift'), ['launch']);
    },
  );

  test(
    'a definitive RPC rejection keeps the session usable after one dispatch',
    () async {
      await drive([
        send('> ', 'mcp list rpc-rejected'),
        send('approve> ', 'y'),
        send(
          '"id":"mcp:rpc-rejected:echo"',
          'mcp call rpc-rejected echo {"text":"once"}',
        ),
        send('approve> ', 'y'),
        send('mcpRemoteError', 'mcp list rpc-rejected'),
        send('approve> ', 'y'),
        send('"id":"mcp:rpc-rejected:echo"', '/exit'),
      ]);
      final result = events().singleWhere(
        (row) => row['type'] == 'toolFinished' && row['name'] == 'mcp_invoke',
      )['result'];
      expect(result, {
        'status': 'rejected',
        'reason': 'mcpRemoteError',
        'rpcCode': -32601,
      });
      expect(log('rpc-rejected'), ['launch', 'call']);
    },
  );

  test(
    'ambiguous response stops the turn without an automatic retry',
    () async {
      await drive([
        send('> ', 'mcp list unknown'),
        send('approve> ', 'y'),
        send(
          '"id":"mcp:unknown:echo"',
          'mcp call unknown echo {"text":"once"}',
        ),
        send('approve> ', 'y'),
        send('mcpOutcomeUnknown', '/exit'),
      ]);
      expect(log('unknown'), ['launch', 'call']);
      final started = events().singleWhere(
        (row) => row['type'] == 'toolStarted' && row['name'] == 'mcp_invoke',
      );
      final call = started['toolCallId'] as String;
      await drive(
        [
          send('> ', 'read note.txt'),
          (
            'resolve the interrupted effect with /resolve $call.',
            () {
              expect(
                events().where(
                  (row) =>
                      row['type'] == 'runStarted' &&
                      row['message'] == 'read note.txt',
                ),
                isEmpty,
              );
              expect(
                events().where((row) => row['type'] == 'toolReconciled'),
                isEmpty,
              );
              expect(log('unknown'), ['launch', 'call']);
              return '/resolve $call';
            },
          ),
          send('"reconciliation":"unknown"', 'read note.txt'),
          send('original', '/exit'),
        ],
        extra: ['--resume'],
      );
      final reconciled = events()
          .where((row) => row['type'] == 'toolReconciled')
          .single;
      expect(reconciled['toolCallId'], call);
      expect(reconciled['result']['status'], 'unknown');
      expect(
        events().where(
          (row) =>
              row['type'] == 'runStarted' && row['message'] == 'read note.txt',
        ),
        hasLength(1),
      );
      expect(log('unknown'), ['launch', 'call']);
    },
  );

  test(
    'process restart requires reconciliation and does not repeat an effect',
    () async {
      await drive([
        send('> ', 'mcp list interrupt'),
        send('approve> ', 'y'),
        send('"id":"mcp:interrupt:echo"', '/exit'),
      ]);
      final process = await start(['--resume']);
      addTearDown(process.kill);
      final drained = process.stderr.drain<void>();
      var output = '';
      var sent = false, approved = false;
      final reader = process.stdout.transform(utf8.decoder).listen((chunk) {
        output += chunk;
        if (!sent && output.contains('> ')) {
          sent = true;
          process.stdin.writeln('mcp call interrupt echo {"text":"once"}');
        }
        if (!approved && output.contains('approve> ')) {
          approved = true;
          process.stdin.writeln('y');
        }
      });
      final stop = DateTime.now().add(const Duration(seconds: 15));
      while (!log('interrupt').contains('call') &&
          DateTime.now().isBefore(stop)) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(log('interrupt'), ['launch', 'launch', 'call'], reason: output);
      expect(process.kill(ProcessSignal.sigkill), isTrue);
      await process.exitCode;
      await reader.cancel();
      await drained;
      final started = events().lastWhere(
        (row) => row['type'] == 'toolStarted' && row['name'] == 'mcp_invoke',
      );
      await drive(
        [
          send('> ', '/resolve ${started['toolCallId']}'),
          send('unknown', 'read note.txt'),
          send('original', '/exit'),
        ],
        extra: ['--resume'],
      );
      expect(
        events()
            .where((row) => row['type'] == 'toolReconciled')
            .single['result']['status'],
        'unknown',
      );
      expect(log('interrupt'), ['launch', 'launch', 'call']);
    },
  );

  test('the host block list applies before and after expert handoff', () async {
    final settings = jsonDecode(config.readAsStringSync()) as Json;
    settings['agents'] = {
      'editor': {
        'model': 'scripted:test',
        'instructions': 'Inspect the supplied source.',
        'tools': ['capability_discover', 'mcp_discover', 'mcp_invoke'],
        'mcp': ['echo'],
      },
    };
    settings['expertRoutes'] = {
      'editor': ['mcp list echo'],
    };
    settings['policy'] = {
      'block': [p.basenameWithoutExtension(fixture)],
    };
    config.writeAsStringSync(jsonEncode(settings));
    await drive([
      send('you> ', 'mcp list unknown'),
      send('"code":"blocklisted"', 'mcp list echo'),
      send('Owner: editor', ''),
      send('"code":"blocklisted"', '/exit'),
    ]);
    await drive(
      [
        send('owner      editor', ''),
        send('you> ', 'mcp list echo'),
        send('"code":"blocklisted"', '/exit'),
      ],
      extra: ['--resume'],
    );
    expect(log('unknown'), isEmpty);
    expect(log('echo'), isEmpty);

    // Explicitly remove the block in a new conversation as a positive control.
    settings.remove('policy');
    config.writeAsStringSync(jsonEncode(settings));
    await drive([
      send('you> ', 'mcp list echo'),
      send('approve> ', 'y'),
      send('"id":"mcp:echo:echo"', 'mcp call echo echo {"text":"fixture"}'),
      send('approve> ', 'y'),
      send('"content":["fixture","[redacted]"]', '/exit'),
    ]);
    expect(log('echo'), ['launch', 'call']);
    settings['policy'] = {
      'block': [p.basenameWithoutExtension(fixture)],
    };
    (settings['agents']['editor'] as Json)['permissionMode'] = 'plan';
    config.writeAsStringSync(jsonEncode(settings));
    await drive(
      [
        send('permissions revoked', ''),
        send('you> ', 'mcp list echo'),
        send('authority has changed.', '/return'),
        send('Owner: primary', 'mcp list unknown'),
        send('"code":"blocklisted"', 'mcp list echo'),
        send('Owner: editor', ''),
        send('"code":"blocklisted"', '/exit'),
      ],
      extra: ['--resume'],
    );
    expect(log('echo'), ['launch', 'call']);
    expect(log('unknown'), isEmpty);
  });

  test(
    'revoked expert reconciliation is discoverable from the primary CLI',
    () async {
      final settings = jsonDecode(config.readAsStringSync()) as Json;
      settings['agents'] = {
        'editor': {
          'model': 'scripted:test',
          'instructions': 'Handle the inspection.',
          'tools': ['capability_discover', 'mcp_discover', 'mcp_invoke'],
          'mcp': ['unknown'],
        },
      };
      settings['expertRoutes'] = {
        'editor': ['mcp list unknown'],
      };
      config.writeAsStringSync(jsonEncode(settings));
      await drive([
        send('you> ', 'mcp list unknown'),
        send('approve> ', 'y'),
        send(
          '"id":"mcp:unknown:echo"',
          'mcp call unknown echo {"text":"once"}',
        ),
        send('approve> ', 'y'),
        send('mcpOutcomeUnknown', '/exit'),
      ]);
      expect(log('unknown'), ['launch', 'call']);
      settings.remove('agents');
      config.writeAsStringSync(jsonEncode(settings));
      final listing = await drive(
        [send('you> ', '/resolve-expert'), send('RECEIPT.', '/exit')],
        extra: ['--resume'],
      );
      final call = RegExp(
        r'/resolve-expert ([a-zA-Z0-9_-]+) RECEIPT',
      ).firstMatch(listing)!.group(1)!;
      expect(listing, isNot(contains('{"text":"once"}')));
      await drive(
        [
          send('you> ', '/return'),
          send(
            'RECEIPT after checking',
            '/resolve-expert $call verified-fixture',
          ),
          send(
            'Verified outcome recorded.',
            '/resolve-expert $call verified-fixture',
          ),
          send('Verified outcome recorded.', '/return'),
          send('Owner: primary', 'read note.txt'),
          send('original', '/exit'),
        ],
        extra: ['--resume'],
      );
      final journal = Directory(
        p.join(store.path, 'agent-sessions', 'handoffs'),
      ).listSync().whereType<Directory>().single;
      final reconciled = Session.history(
        journal,
      ).where((row) => row['type'] == 'toolReconciled').single;
      expect(reconciled['toolCallId'], call);
      expect(log('unknown'), ['launch', 'call']);
    },
  );

  test('model-writable configuration cannot register launchers', () async {
    final inside = config.copySync(p.join(work.path, 'config.json'));
    final process = await start([], inside);
    addTearDown(process.kill);
    await process.stdin.close();
    final output = process.stdout.transform(utf8.decoder).join();
    final errors = process.stderr.transform(utf8.decoder).join();
    expect(await process.exitCode, isNot(0));
    expect('${await output}${await errors}', contains('outside the workspace'));
    expect(log('echo'), isEmpty);
  });
}
