import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/graph_io.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:harness_cli/harness_cli.dart';
import 'package:harness_cli/src/app/args.dart';
import 'package:harness_cli/src/app/graph_command.dart';
import 'package:harness_cli/src/app/providers.dart' show providers;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/cli_terminal.dart';

final manifest = File(p.absolute('../../example/graphs/review.json'));
typedef Json = Map<String, dynamic>;

void main() {
  late Directory scratch;
  late Directory store;

  late String executable;

  Future<String> compile(String source, String name) async {
    final executable = p.join(
      scratch.path,
      Platform.isWindows ? '$name.exe' : name,
    );
    final result = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'exe',
      source,
      '-o',
      executable,
    ]);
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    return executable;
  }

  setUpAll(() async {
    scratch = Directory.systemTemp.createTempSync('harness-graph-cli-');
    executable = await compile('bin/harness.dart', 'harness');
  });
  tearDownAll(() => scratch.deleteSync(recursive: true));
  setUp(() => store = scratch.createTempSync('store-'));

  List<String> args(String command, [List<String> options = const []]) => [
    'graph',
    command,
    '--store',
    store.path,
    '--id',
    'example',
    ...options,
  ];

  File fixture({bool unqueryable = false, int? budget}) {
    if (!Platform.isWindows && !unqueryable && budget == null) return manifest;
    final plan = jsonDecode(manifest.readAsStringSync()) as Json;
    if (budget != null) plan['budget'] = budget;
    if (Platform.isWindows) plan['snapshot'] = <String, String>{};
    for (final task in (plan['tasks'] as List).cast<Json>()) {
      if (Platform.isWindows) task.remove('snapshot');
      if (unqueryable && task['id'] == 'publish-a')
        task['role'] = 'external-consumer';
    }
    if (!Platform.isWindows) {
      File(p.join(store.path, 'proposal.txt')).writeAsBytesSync(
        File(p.join(manifest.parent.path, 'proposal.txt')).readAsBytesSync(),
      );
    }
    return File(p.join(store.path, 'fixture.json'))
      ..writeAsStringSync(jsonEncode(plan));
  }

  Json output(ProcessResult result) {
    expect(result.stderr, isEmpty);
    return jsonDecode(result.stdout as String) as Json;
  }

  Iterable<Json> graphJournal() =>
      Session.history(Directory(p.join(store.path, 'graphs', 'example')));

  Iterable<Json> childJournal(String id) => Session.history(
    Directory(p.join(store.path, 'graphs', 'example', 'workers', id)),
  );

  int effects() => Directory(
    p.join(store.path, 'graph-effects'),
  ).listSync().where((entry) => entry.path.endsWith('.json')).length;

  test(
    'compiled graph invokes model subagents and reuses committed receipts',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final requests = <Json>[];
      server.listen((request) async {
        final body =
            jsonDecode(await utf8.decoder.bind(request).join()) as Json;
        final messages = (body['messages'] as List).cast<Json>();
        final prompt = messages.last['content'] as String;
        final work =
            jsonDecode(prompt.substring(prompt.indexOf('\n') + 1)) as Json;
        requests.add({...work, 'tools': body['tools']});
        final outputs = work['requiredOutputs'] as List;
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'choices': [
              {
                'index': 0,
                'message': {
                  'role': 'assistant',
                  'content': jsonEncode({
                    for (final output in outputs)
                      output: 'model:${work['task']}',
                  }),
                },
                'finish_reason': 'stop',
              },
            ],
          }),
        );
        await request.response.close();
      });
      final config = File(p.join(store.path, 'config.json'))
        ..writeAsStringSync(
          jsonEncode({
            'schemaVersion': 2,
            'connections': {
              'fixture': {
                'protocol': 'openai',
                'baseUrl': 'http://127.0.0.1:${server.port}/v1',
                'apiKeyEnv': 'GRAPH_TEST_FIXTURE_KEY',
                'stream': false,
              },
            },
          }),
        );
      Future<ProcessResult> cli(
        String command, [
        List<String> options = const [],
      ]) => Process.run(
        executable,
        args(command, [
          '--model',
          'fixture/graph-test',
          '--config',
          config.path,
          ...options,
        ]),
        environment: {'GRAPH_TEST_FIXTURE_KEY': 'fixture-only'},
      );
      final paused = await cli('run', [
        '--manifest',
        fixture().path,
        '--pause-after-receipt',
        'publish-a',
      ]);
      expect(paused.exitCode, 1, reason: paused.stderr.toString());
      expect(output(paused)['state'], 'incomplete');
      final before = requests.map((work) => work['task']).toList();
      expect(before, containsAll(['review-a', 'review-b', 'synthesis']));
      final review = requests.singleWhere((work) => work['task'] == 'review-a');
      expect(review['tools'] as List? ?? [], isEmpty);
      expect(
        review['snapshot']['proposal'],
        File(p.join(manifest.parent.path, 'proposal.txt')).readAsStringSync(),
      );
      final wrongExecutor = await Process.run(executable, args('resume'));
      expect(wrongExecutor.exitCode, isNot(0));
      expect(wrongExecutor.stderr, contains('Graph model executor differs'));
      final done = await cli('resume');
      expect(done.exitCode, 0, reason: done.stderr.toString());
      final result = output(done);
      final recorded = requests.map((work) => work['task']).toList();
      expect(
        recorded,
        unorderedEquals([
          'review-a',
          'review-b',
          'synthesis',
          'publish-a',
          'publish-b',
        ]),
      );
      final publish = requests.singleWhere(
        (work) => work['task'] == 'publish-a',
      );
      expect(publish['effectReceipt'], isA<String>());
      expect(publish['inputs'], {'summary': 'model:synthesis'});
      expect(output(await cli('resume'))['digest'], result['digest']);
      expect(requests, hasLength(5));
      expect(effects(), 1);
    },
    skip: !providers.containsKey('openai')
        ? 'Requires the OpenAI Chat loopback fixture.'
        : Platform.isWindows,
  );

  test(
    'normal CLI pauses after receipt and publishes exactly once after resume',
    () async {
      Future<ProcessResult> cli(
        String command, [
        List<String> options = const [],
      ]) => Process.run(executable, args(command, options));
      final first = await cli('run', [
        '--manifest',
        fixture().path,
        '--pause-after-receipt',
        'publish-a',
      ]);
      expect(first.exitCode, 1);
      final paused = output(first);
      final tasks = paused['tasks'] as Json;
      expect(tasks['review-a']['session'], isNot(tasks['review-b']['session']));
      expect(
        tasks['review-a']['snapshotDigest'],
        tasks['review-b']['snapshotDigest'],
      );
      expect(tasks['publish-a']['status'], 'interrupted');
      expect(tasks['publish-b']['status'], 'committed');
      final status = await cli('status');
      expect(status.exitCode, 0);
      expect(output(status)['state'], 'incomplete');
      final resumed = output(await cli('resume'));
      expect(resumed['state'], 'completed');
      expect(resumed['aggregate'].map((item) => item['task']), [
        'publish-a',
        'publish-b',
      ]);
      expect(output(await cli('resume'))['digest'], resumed['digest']);
      expect(effects(), 1);
      expect(
        graphJournal().where((row) => row['type'] == 'publish'),
        hasLength(1),
      );
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'normal graph CLI confines memory to the worker and imports admitted artifacts',
    () async {
      final workspace = scratch.createTempSync('workspace-');
      final options = ['--memory', '--workspace', workspace.path];
      final process = await Process.start(
        executable,
        args('run', [
          ...options,
          '--manifest',
          manifest.path,
          '--pause-after-receipt',
          'publish-a',
        ]),
      );
      final stdout = process.stdout.transform(utf8.decoder).join();
      final stderr = process.stderr.transform(utf8.decoder).join();
      process.stdin.write('y\ny\ny\n');
      await process.stdin.close();
      expect(await process.exitCode, 1, reason: await stderr);
      final first = jsonDecode(await stdout) as Json;
      expect(first['tasks']['publish-a']['status'], 'interrupted');
      expect(
        RegExp(r'Approve graph memory').allMatches(await stderr),
        hasLength(3),
      );
      final resumed = output(
        await Process.run(executable, args('resume', options)),
      );
      expect(resumed['state'], 'completed');
      for (final aggregate in resumed['aggregate'] as List) {
        final result = jsonDecode(aggregate['value'] as String) as Json;
        expect(result['memory'], {'readOnly': true});
        final summary = jsonDecode(result['summary'] as String) as Json;
        expect(summary['memory'], {
          'siblingScope': true,
          'unboundArtifactDenied': true,
          'admittedArtifact': true,
        });
        for (final binding in ['left', 'right']) {
          expect(jsonDecode(summary[binding] as String)['memory'], {
            'taskScope': true,
          });
        }
        expect(jsonEncode(result), isNot(contains('offline review memo')));
      }
      final graphFiles = store
          .listSync(recursive: true)
          .whereType<File>()
          .where((file) => file.path.endsWith('events.jsonl'));
      expect(
        graphFiles.every(
          (file) => !file.readAsStringSync().contains('offline review memo'),
        ),
        isTrue,
      );
    },
    skip: !(Platform.isMacOS || Platform.isLinux),
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'CLI operator resolution validates arguments and binds the receipt',
    () async {
      final terminal = TestTerminal([]);
      final host = HarnessHost(
        terminal,
        Platform.operatingSystem,
        {},
        Directory.current,
      );
      final harness = Harness(host);
      final external = fixture(unqueryable: true);
      final (:flags, :positional) = parseArgs(
        args('run', ['--manifest', external.path]),
      );
      expect(
        await runGraphCommand(
          host,
          flags,
          positional,
          checkpoint: (point, task) async {
            if (point == 'afterEffect') throw const GraphPause();
          },
        ),
        1,
      );

      final pausedWrites = terminal.writes.length;
      expect(await harness.run(args('resume')), 1);
      expect(
        terminal.writes,
        hasLength(pausedWrites + 1),
        reason: terminal.errors.join(),
      );
      Json snapshot() => jsonDecode(terminal.writes.last) as Json;
      final pending = snapshot()['tasks']['publish-a'];
      expect(pending['status'], 'effectUnresolved');
      final options = [
        '--task',
        'publish-a',
        '--key',
        pending['key'] as String,
      ];
      expect(
        await harness.run(
          args('resolve', [...options, '--receipt', 'verified']),
        ),
        1,
      );
      expect(terminal.errors.last, contains('--dispatch'));
      expect(
        await harness.run(
          args('resolve', [
            ...options,
            '--dispatch',
            '1',
            '--receipt',
            'verified',
          ]),
        ),
        0,
      );
      final resolvedWrites = terminal.writes.length;
      expect(await harness.run(args('resume')), 0);
      expect(
        terminal.writes,
        hasLength(resolvedWrites + 1),
        reason: terminal.errors.join(),
      );
      final published = snapshot()['tasks']['publish-a'];
      expect(published['receiptSource'], 'operator');
      expect(published['dispatches'], 1);
      expect(snapshot()['state'], 'completed');
      expect(
        Directory(p.join(store.path, 'graph-effects'))
            .listSync()
            .whereType<File>()
            .where((file) => file.path.endsWith('.json')),
        hasLength(1),
      );
    },
  );

  test(
    'rejects invalid and effect-free pause targets without creating a store',
    () async {
      for (final target in ['publsh-a', 'publish-b', 'PUBLISH']) {
        final missing = p.join(store.path, 'untouched');
        final result = await Process.run(executable, [
          'graph',
          'run',
          '--store',
          missing,
          '--id',
          'example',
          '--manifest',
          fixture().path,
          '--pause-after-receipt',
          target,
        ]);
        expect(result.exitCode, 1);
        expect(result.stdout, isEmpty);
        expect(
          result.stderr,
          contains(target == 'PUBLISH' ? 'identifier' : 'task with an effect'),
        );
        expect(
          FileSystemEntity.typeSync(missing),
          FileSystemEntityType.notFound,
        );
      }
    },
  );

  test(
    'a Windows snapshot run fails closed before creating a graph or effect',
    () async {
      final result = await Process.run(
        executable,
        args('run', [
          '--manifest',
          manifest.path,
          '--pause-after-receipt',
          'publish-a',
        ]),
      );
      expect(result.exitCode, 1);
      expect(
        result.stderr,
        contains('Secure graph snapshot capture is unavailable'),
      );
      expect(store.listSync(), isEmpty);
    },
    skip: !Platform.isWindows,
  );

  group(
    'process death',
    () {
      late String launcher;
      setUpAll(() async {
        launcher = await compile(
          'test/support/graph_process.dart',
          'graph-process',
        );
      });

      Future<ProcessResult> proc(
        String point,
        String command, [
        List<String> options = const [],
      ]) => Process.run(launcher, [point, ...args(command, options)]);

      for (final point in [
        'beforeDispatch',
        'afterDispatchIntent',
        'afterEffect',
        'afterReceipt',
        'beforeWorkerFinish',
        'afterChild',
        'afterBlob',
        'afterCommit',
        'beforePublication',
        'afterPublication',
      ]) {
        test('keyed recovery at $point', () async {
          final answerBoundary = point == 'beforeWorkerFinish';
          final budget = answerBoundary ? 5 : 6;
          final crash = await proc(point, 'run', [
            '--manifest',
            fixture(budget: answerBoundary ? budget : null).path,
          ]);
          expect(
            crash.exitCode,
            isNegative,
            reason: '${crash.stdout}\n${crash.stderr}',
          );
          final status = output(await proc('-', 'status'));
          expect(
            status['state'],
            point == 'afterPublication' ? 'completed' : 'incomplete',
          );
          if (point == 'afterBlob') {
            expect(status['tasks']['publish-a']['outputs'], isNull);
          }
          if (answerBoundary) {
            expect(status['budget'], {'limit': 5, 'charged': 4, 'reserved': 1});
            final session = status['tasks']['publish-a']['session'] as String;
            expect(childJournal(session).last['type'], 'modelResponded');
            expect(childJournal(session).last['kind'], 'answer');
            expect(
              graphJournal().where((row) => row['type'] == 'publish'),
              isEmpty,
            );
          }
          final resumed = await proc('-', 'resume');
          expect(
            resumed.exitCode,
            0,
            reason: '${resumed.stdout}\n${resumed.stderr}',
          );
          final completed = output(resumed);
          expect(
            output(await proc('-', 'resume'))['digest'],
            completed['digest'],
          );
          expect(completed['budget'], {
            'limit': budget,
            'charged': 5,
            'reserved': 0,
          });
          expect(completed['aggregate'].map((item) => item['task']), [
            'publish-a',
            'publish-b',
          ]);
          expect(
            completed['tasks']['publish-a']['dispatches'],
            point == 'afterDispatchIntent' ? 2 : 1,
          );
          expect(effects(), 1);
          expect(
            File(
              p.join(store.path, 'graph-effects', 'invocations'),
            ).readAsLinesSync(),
            hasLength(1),
          );
          expect(
            graphJournal().where((row) => row['type'] == 'commit'),
            hasLength(5),
          );
          expect(
            graphJournal().where((row) => row['type'] == 'publish'),
            hasLength(1),
          );
          if (answerBoundary) {
            final session =
                completed['tasks']['publish-a']['session'] as String;
            final finish = childJournal(
              session,
            ).singleWhere((row) => row['type'] == 'runFinished');
            expect(finish['recovered'], isTrue);
            expect(completed['tasks']['publish-a']['attempt'], 1);
            expect(
              graphJournal().where((row) => row['type'] == 'admit'),
              hasLength(5),
            );
          }
          for (final task in (completed['tasks'] as Json).values) {
            expect(
              childJournal(
                task['session'] as String,
              ).where((row) => row['type'] == 'runStarted'),
              hasLength(1),
            );
          }
        });
      }

      test(
        'an unqueryable effect blocks recovery until operator records the receipt',
        () async {
          final unqueryable = fixture(unqueryable: true);
          final crash = await proc('afterEffect', 'run', [
            '--manifest',
            unqueryable.path,
          ]);
          expect(crash.exitCode, isNegative);
          for (var attempt = 0; attempt < 2; attempt++) {
            final resume = await proc('-', 'resume');
            expect(resume.exitCode, 1);
            expect(
              output(resume)['tasks']['publish-a']['status'],
              'effectUnresolved',
            );
            expect(
              graphJournal().where((row) => row['type'] == 'publish'),
              isEmpty,
            );
          }
          final external = Directory(p.join(store.path, 'graph-effects'))
              .listSync()
              .whereType<File>()
              .singleWhere((file) => file.path.endsWith('.json'));
          final receipt = jsonDecode(external.readAsStringSync()) as Json;
          final options = [
            '--task',
            'publish-a',
            '--key',
            receipt['key'] as String,
            '--dispatch',
            '1',
            '--receipt',
            receipt['receipt'] as String,
          ];
          final incorrect = [...options]..[3] = 'another-key';
          expect((await proc('-', 'resolve', incorrect)).exitCode, isNonZero);
          expect((await proc('-', 'resolve', options)).exitCode, 0);
          expect((await proc('-', 'resolve', options)).exitCode, 0);
          final completed = output(await proc('-', 'resume'));
          expect(completed['state'], 'completed');
          expect(completed['tasks']['publish-a']['receiptSource'], 'operator');
          expect(effects(), 1);
          expect(
            File(
              p.join(store.path, 'graph-effects', 'invocations'),
            ).readAsLinesSync(),
            hasLength(1),
          );
          expect(
            graphJournal().where((row) => row['type'] == 'publish'),
            hasLength(1),
          );
        },
      );
      test(
        'an interrupted sibling retries once using the remaining unit',
        () async {
          final crash = await proc('whileSiblingRuns', 'run', [
            '--manifest',
            manifest.path,
          ]);
          expect(
            crash.exitCode,
            isNegative,
            reason: '${crash.stdout}\n${crash.stderr}',
          );
          final before = output(await proc('-', 'status'));
          expect(before['tasks']['publish-b']['status'], 'interrupted');
          expect(before['budget'], {'limit': 6, 'charged': 3, 'reserved': 2});
          final recovered = await proc('-', 'resume');
          expect(
            recovered.exitCode,
            0,
            reason: '${recovered.stdout}\n${recovered.stderr}',
          );
          final after = output(recovered);
          expect(after['budget'], {'limit': 6, 'charged': 6, 'reserved': 0});
          expect(after['tasks']['publish-b']['attempt'], 2);
          expect(after['tasks']['publish-a']['attempt'], 1);
          expect(after['tasks']['publish-a']['dispatches'], 1);
          expect(effects(), 1);
          expect(output(await proc('-', 'resume'))['digest'], after['digest']);
          expect(
            graphJournal().where((row) => row['type'] == 'publish'),
            hasLength(1),
          );
        },
      );

      test(
        'a bound no-effect attestation permits one fresh dispatch',
        () async {
          final unqueryable = fixture(unqueryable: true);
          final crash = await proc('afterDispatchIntent', 'run', [
            '--manifest',
            unqueryable.path,
          ]);
          expect(crash.exitCode, isNegative);
          final resume = await proc('-', 'resume');
          expect(resume.exitCode, 1);
          final pending = output(resume)['tasks']['publish-a'];
          expect(pending['status'], 'effectUnresolved');
          expect(
            Directory(p.join(store.path, 'graph-effects')).existsSync(),
            isFalse,
          );
          final options = [
            '--task',
            'publish-a',
            '--key',
            pending['key'] as String,
            '--dispatch',
            '1',
            '--no-effect-evidence',
            'Recorder never started',
          ];
          expect((await proc('-', 'resolve', options)).exitCode, 0);
          expect((await proc('-', 'resolve', options)).exitCode, 0);
          final completed = output(await proc('-', 'resume'));
          expect(completed['state'], 'completed');
          expect(completed['tasks']['publish-a']['dispatches'], 2);
          expect(effects(), 1);
          expect((await proc('-', 'resolve', options)).exitCode, 0);
          expect(
            graphJournal().where((row) => row['type'] == 'publish'),
            hasLength(1),
          );
        },
      );

      test(
        'another coordinator cannot publish while the run lock is held',
        () async {
          final active = await Process.start(launcher, [
            'holdPublication',
            ...args('run', ['--manifest', manifest.path]),
          ]);
          final activeStderr = active.stderr.transform(utf8.decoder).join();
          final activeStdout = active.stdout.transform(utf8.decoder).join();
          final ready = File(p.join(store.path, 'publication-ready'));
          final release = File(p.join(store.path, 'publication-release'));
          try {
            for (var tries = 0; !ready.existsSync() && tries < 200; tries++) {
              await Future<void>.delayed(const Duration(milliseconds: 20));
            }
            expect(ready.existsSync(), isTrue);
            final raced = await Process.run(executable, args('resume'));
            expect(raced.exitCode, 1);
            expect(raced.stdout, isEmpty);
            expect(raced.stderr, contains('Session busy'));
            expect(
              graphJournal().where((row) => row['type'] == 'publish'),
              isEmpty,
            );
            release.createSync();
            expect(await active.exitCode, 0, reason: await activeStderr);
            final completed = jsonDecode(await activeStdout) as Json;
            expect(completed['state'], 'completed');
            final resumed = await Process.run(executable, args('resume'));
            expect(resumed.exitCode, 0);
            expect(output(resumed)['digest'], completed['digest']);
            expect(
              graphJournal().where((row) => row['type'] == 'publish'),
              hasLength(1),
            );
          } finally {
            active.kill();
          }
        },
      );
    },
    skip: Platform.isWindows
        ? 'Process death matrix uses POSIX SIGKILL'
        : false,
  );
}
