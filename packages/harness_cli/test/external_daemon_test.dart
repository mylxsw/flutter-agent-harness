@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/runtime.dart' show Json, newId;
import 'package:flutter_agent_harness/session.dart';
import 'package:flutter_agent_harness/rules.dart' show RuleStore;
import 'package:flutter_agent_harness/src/graph_files.dart';
import 'package:harness_cli/src/daemon/transport.dart';
import 'package:harness_cli/src/app/providers.dart' show providers;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'task_cli_test.dart' show until, untilAsync;

late String _binary;

void main() {
  Directory? build;
  setUpAll(() async {
    if (Platform.environment['HARNESS_ACCEPTANCE_BINARY'] case final binary?) {
      _binary = binary;
      return;
    }
    build = Directory.systemTemp.createTempSync('harness-daemon-build-');
    _binary = p.join(build!.path, 'harness');
    final built = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'exe',
      'bin/harness.dart',
      '-o',
      _binary,
    ]);
    expect(built.exitCode, 0, reason: '${built.stdout}\n${built.stderr}');
  });
  tearDownAll(() => build?.deleteSync(recursive: true));
  _externalDaemonCase(false, detached: true);
  _externalDaemonCase(false);
  _externalDaemonCase(true);
  _externalDaemonCase(false, hold: _WriterHold.live);
  _externalDaemonCase(false, hold: _WriterHold.startup);
  _externalDaemonCase(true, hold: _WriterHold.recovery);
  _externalDaemonCase(false, invalidConfig: true);
}

enum _WriterHold { live, startup, recovery }

void _externalDaemonCase(
  bool interruptResume, {
  _WriterHold? hold,
  bool invalidConfig = false,
  bool detached = false,
}) {
  test(
    detached
        ? 'compiled daemon polls with detached clients while schedules run'
        : invalidConfig
        ? 'compiled daemon retains pending wake after a failed resume'
        : hold == null
        ? 'compiled daemon recovers external parent (kill during resume: $interruptResume)'
        : 'compiled daemon retains pending wake under ${hold.name} writer contention',
    () async {
      final temp = Directory.systemTemp.createTempSync(
        'harness-external-daemon-',
      );
      addTearDown(() => temp.deleteSync(recursive: true));
      final root = temp.resolveSymbolicLinksSync();
      final workspace = Directory(p.join(root, 'work'))..createSync();
      final store = Directory(p.join(root, 'store'));
      final session = p.basename(SessionStore(store).create(workspace).path);
      final journal = Directory(p.join(store.path, session));
      var getCount = 0, dispatches = 0, modelCalls = 0;
      const cycleMs = 1000;
      var terminal = false;
      int? terminalPoll, terminalGetMs;
      final ready = Stopwatch();
      late DateTime terminalAt;
      final heldResponse = Completer<void>();
      addTearDown(() {
        if (!heldResponse.isCompleted) heldResponse.complete();
      });
      int? modelResumeMs;
      List<Json>? resumedJournalAtRequest;
      String? jobKey;
      final backend = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => backend.close(force: true));
      backend.listen((request) async {
        final body = await utf8.decoder.bind(request).join();
        final response = request.response;
        response.headers.contentType = ContentType.json;
        if (request.uri.path.startsWith('/jobs/')) {
          final key = request.uri.pathSegments.last;
          if (request.method == 'PUT') {
            expect(jsonDecode(body)['prompt'], 'inspect sample');
            expect(jobKey == null || jobKey == key, true);
            jobKey = key;
            dispatches++;
            response.statusCode = HttpStatus.accepted;
          } else if (request.method == 'GET' && key == jobKey) {
            getCount++;
            if (terminal) {
              terminalPoll ??= getCount;
              terminalGetMs ??= ready.elapsedMilliseconds;
            }
            response.write(
              jsonEncode({
                'state': terminal ? 'succeeded' : 'running',
                'progress': '$getCount',
                if (terminal)
                  'data': {
                    'answer': 'verified external result',
                    'artifacts': ['verification.txt'],
                  },
              }),
            );
          } else {
            fail('Unexpected job request ${request.method}');
          }
          await response.close();
          if (getCount == 10 && request.method == 'GET') {
            await Future<void>.delayed(
              const Duration(milliseconds: cycleMs ~/ 2),
            );
            terminalAt = DateTime.now().toUtc();
            ready.start();
            terminal = true;
          }
          return;
        }
        expect(request.method, 'POST');
        expect(request.uri.path, '/v1/chat/completions');
        modelCalls++;
        final input = jsonDecode(body) as Json;
        final messages = (input['messages'] as List).cast<Json>();
        Json message;
        if (modelCalls == 1) {
          message = {
            'role': 'assistant',
            'tool_calls': [
              {
                'id': 'call_external',
                'type': 'function',
                'function': {
                  'name': 'task_dispatch',
                  'arguments': jsonEncode({
                    'target': 'mcp:fixture',
                    'title': 'Inspect fixture',
                    'prompt': 'inspect sample',
                    'workspaceMode': 'remote',
                    'watch': {'pollIntervalMs': cycleMs},
                    'wait': true,
                  }),
                },
              },
            ],
          };
        } else {
          expect(modelCalls, 2);
          expect(terminal, true);
          final result = messages.where((row) => row['role'] == 'tool').single;
          final data = jsonDecode(result['content'] as String);
          expect(data['state'], 'succeeded');
          expect(data['answer'], 'verified external result');
          modelResumeMs = ready.elapsedMilliseconds;
          final rows = Session.history(journal).toList();
          final resumed = rows.indexWhere((row) => row['type'] == 'runResumed');
          resumedJournalAtRequest = resumed < 0 ? [] : rows.sublist(resumed);
          if (interruptResume) await heldResponse.future;
          message = {
            'role': 'assistant',
            'content': 'Parent verified external result',
          };
        }
        response.write(
          jsonEncode({
            'id': 'model-$modelCalls',
            'model': 'task-test',
            'choices': [
              {
                'index': 0,
                'message': message,
                'finish_reason': modelCalls == 1 ? 'tool_calls' : 'stop',
              },
            ],
            'usage': {
              'prompt_tokens': 8,
              'completion_tokens': 4,
              'total_tokens': 12,
            },
          }),
        );
        await response.close();
      });
      final endpointUrl = 'http://127.0.0.1:${backend.port}';
      File(p.join(store.path, 'external-agents.json')).writeAsStringSync(
        jsonEncode({
          'mcp:fixture': {'endpoint': '$endpointUrl/jobs'},
        }),
      );
      final config = File(p.join(root, 'config.json'))
        ..writeAsStringSync(
          jsonEncode({
            'schemaVersion': 2,
            'connections': {
              'fixture': {
                'protocol': 'openai',
                'baseUrl': '$endpointUrl/v1',
                'apiKeyEnv': 'EXTERNAL_TEST_FIXTURE_KEY',
                'stream': false,
              },
            },
          }),
        );
      final output = StringBuffer();
      final endpoint = DaemonEndpoint(store.path);

      Future<(Process, DaemonConnection)> start({bool autoIdle = false}) async {
        final daemon = await Process.start(
          _binary,
          ['daemon', 'serve', '--store', store.path],
          environment: {
            'EXTERNAL_TEST_FIXTURE_KEY': 'fixture-only',
            if (autoIdle) ...{
              detachedDaemonEnvironment: '1',
              'HARNESS_DAEMON_IDLE_SECONDS': '1',
            },
          },
        );
        daemon.stdout.transform(utf8.decoder).listen(output.write);
        daemon.stderr.transform(utf8.decoder).listen(output.write);
        var exited = false;
        unawaited(daemon.exitCode.then((_) => exited = true));
        addTearDown(() async {
          if (!exited) {
            daemon.kill(ProcessSignal.sigkill);
            await daemon.exitCode;
          }
        });
        DaemonConnection? result;
        await untilAsync(() async {
          if (exited) fail('Daemon exited before readiness. $output');
          try {
            final client = await endpoint.ensureRunning(start: false);
            try {
              if ((await client.call('daemon.ping'))['pid'] == daemon.pid) {
                result = client;
                return true;
              }
            } finally {
              if (result != client) client.close();
            }
          } on Exception {
            // The stale endpoint can remain until the restarted listener binds.
          }
          return false;
        });
        addTearDown(result!.close);
        return (daemon, result!);
      }

      final (first, client) = await start(autoIdle: detached);
      unawaited(
        client
            .call('session.turn', {
              'sessionId': session,
              'requestId': newId(),
              'text': 'delegate an external read',
              'cwd': workspace.path,
              'config': config.path,
              'model': 'fixture/task-test',
              'permissionMode': 'default',
              'resume': false,
              'images': [],
            })
            .then<void>((_) {}, onError: (Object _, StackTrace _) {}),
      );
      Iterable<Json> events(String kind) =>
          Session.history(journal).where((row) => row['type'] == kind);

      await until(() => events('runPaused').isNotEmpty && getCount >= 4);
      final pause = events('runPaused').single;
      expect(pause['reason'], 'awaitingTasks');
      expect(modelCalls, 1);
      expect(events('runResumed'), isEmpty);
      late Json initial;
      await untilAsync(() async {
        initial =
            (await client.call('task.list', {'sessionId': session}) as List)
                    .single
                as Json;
        return (initial['pollCount'] as int) >= 4 &&
            initial['nextPollAt'] != null;
      });
      expect(initial['state'], 'running');
      expect(initial['pollCount'], greaterThanOrEqualTo(4));
      expect(initial['nextPollInMs'], inInclusiveRange(0, cycleMs));
      expect(initial['nextPollAt'], isA<String>());
      expect(initial['polling'], true);

      String? pausedSchedule;
      String? completedSchedule, latestScheduledSession, startupSchedule;
      if (detached) {
        for (var round = 0; round < 12; round++) {
          final reconnect = await endpoint.ensureRunning(start: false);
          try {
            final ready = await reconnect
                .events({'sessionId': session})
                .firstWhere((event) => event['kind'] == 'ready');
            expect(ready['cursor'], isA<int>());
          } finally {
            reconnect.close();
          }
        }
        Future<dynamic> cli(List<String> args) async {
          final result = await Process.run(_binary, [
            ...args,
            '--store',
            store.path,
          ]);
          expect(result.exitCode, 0, reason: '${result.stderr}');
          return jsonDecode(result.stdout as String);
        }

        for (final (flag, value) in [
          ('--budget-usd', 'invalid'),
          ('--max-turns', '1'),
        ]) {
          final rejected = await Process.run(_binary, [
            'schedule',
            'add',
            '--store',
            store.path,
            '--workspace',
            workspace.path,
            '--config',
            config.path,
            '--model',
            'scripted:test',
            '--every',
            '1',
            '--max-runs',
            '1',
            flag,
            value,
            'must not be registered',
          ]);
          expect(rejected.exitCode, 1);
          expect(
            rejected.stderr,
            contains('Unsupported schedule add option: $flag.'),
          );
        }
        expect(await cli(['schedule', 'list']), isEmpty);

        Future<Json> addSchedule(String seconds, String maxRuns) async =>
            await cli([
                  'schedule',
                  'add',
                  '--workspace',
                  workspace.path,
                  '--config',
                  config.path,
                  '--model',
                  'scripted:test',
                  '--every',
                  seconds,
                  '--max-runs',
                  maxRuns,
                  'schedule fixture',
                ])
                as Json;

        final added = await Future.wait([
          addSchedule('1', '2'),
          addSchedule('1', '1'),
        ]);
        final schedule = added.first, concurrent = added.last;
        expect(schedule['nextFireAt'], isA<String>());
        expect(schedule['maxRuns'], 2);
        // The schedule and watcher run independently with all clients detached.
        client.close();
        late List<Json> settled;
        await untilAsync(() async {
          settled = (await cli(['schedule', 'list']) as List).cast<Json>();
          return settled.length == 2 &&
              settled.every(
                (row) =>
                    row['lastStatus'] == 'succeeded' &&
                    row['runs'] == row['maxRuns'],
              );
        });
        completedSchedule = schedule['id'] as String;
        final journals = <(String, int), String>{};
        for (final dir in SessionStore(store).list()) {
          final rows = Session.history(dir).toList();
          if (rows.first['schedule'] case final Json origin) {
            final id = origin['id'] as String;
            final occurrence = origin['occurrence'] as int;
            journals[(id, occurrence)] = rows.first['sessionId'] as String;
            expect(
              rows.lastWhere((row) => row['type'] == 'runFinished')['answer'],
              'You said: schedule fixture',
            );
          }
        }
        expect(journals, hasLength(3));
        for (final row in settled) {
          final id = row['id'] as String, count = row['runs'] as int;
          expect(row['nextFireAt'], isNull);
          expect(row['lastSessionId'], journals[(id, count)]);
          expect(row['lastSessionId'], isA<String>());
          expect(row['lastSessionId'], isNot(session));
        }
        latestScheduledSession = journals[(completedSchedule, 2)]!;
        expect(await cli(['schedule', 'delete', concurrent['id'] as String]), {
          'deleted': true,
        });
        startupSchedule = (await addSchedule('60', '1'))['id'] as String;
        pausedSchedule = (await addSchedule('60', '2'))['id'] as String;
        expect(
          await cli(['schedule', 'pause', pausedSchedule]),
          allOf(containsPair('paused', true), containsPair('nextFireAt', null)),
        );
        expect(getCount, greaterThan(4));
      }

      final watch = File(
        p.join(store.path, 'external-agents', 'watches', '$jobKey.json'),
      );
      Json watchRow() => jsonDecode(watch.readAsStringSync()) as Json;
      SessionWriter? heldWriter;
      Future<void> holdWriter() async {
        heldWriter = await SessionWriter.open(journal);
      }

      void releaseWriter() {
        heldWriter?.close();
        heldWriter = null;
      }

      addTearDown(releaseWriter);
      Future<Json> expectWakeHeld(
        DaemonConnection connection, {
        required bool resumed,
      }) async {
        await untilAsync(() async {
          final tasks =
              await connection.call('task.list', {'sessionId': session})
                  as List;
          return tasks.single['state'] == 'succeeded';
        });
        // Let the daemon run its retry sweep while the writer stays locked.
        await Future<void>.delayed(const Duration(milliseconds: 1300));
        final row = watchRow();
        expect(row['watch']['active'], false);
        expect(row['wakes'], hasLength(1));
        expect(events('runResumed'), hasLength(resumed ? 1 : 0));
        expect(events('runFinished'), isEmpty);
        expect(modelCalls, resumed ? 2 : 1);
        return row;
      }

      if (hold == _WriterHold.live || hold == _WriterHold.startup) {
        await holdWriter();
      }
      var running = detached
          ? (first, await endpoint.ensureRunning(start: false))
          : (first, client);
      if (detached) addTearDown(running.$2.close);
      final configContents = invalidConfig ? config.readAsStringSync() : null;
      if (invalidConfig) config.writeAsStringSync('{');
      if (hold != _WriterHold.live && !detached) {
        expect(first.kill(ProcessSignal.sigkill), true);
        expect(await first.exitCode, -9);
        running = await start();
      }
      Json? pendingWake;
      if (configContents != null) {
        await until(
          () => output.toString().contains('could not reconcile external work'),
        );
        pendingWake = await expectWakeHeld(running.$2, resumed: false);
        config.writeAsStringSync(configContents);
      }
      if (hold == _WriterHold.live || hold == _WriterHold.startup) {
        pendingWake = await expectWakeHeld(running.$2, resumed: false);
        if (hold == _WriterHold.startup) {
          expect(running.$1.kill(ProcessSignal.sigkill), true);
          expect(await running.$1.exitCode, -9);
          running = await start();
          await expectWakeHeld(running.$2, resumed: false);
        }
        releaseWriter();
      }
      final (second, resumedClient) = running;
      // The same isolate receives the loopback model request. Leave it free
      // to service HTTP while observing the journal on a busy filesystem.
      Json? observedResume;
      await untilAsync(() async {
        observedResume = (await Session.historyAsync(
          journal,
        )).where((row) => row['type'] == 'runResumed').firstOrNull;
        return observedResume != null;
      });
      final journalResumeMs = ready.elapsedMilliseconds;
      expect(ready.isRunning, true);
      final resume = observedResume!;
      expect(resume['runId'], pause['runId']);
      if (pendingWake != null) {
        expect(resume['externalWakeIds'], [
          (pendingWake['wakes'] as List).single['id'],
        ]);
      }
      await until(() => modelResumeMs != null);
      if (interruptResume) {
        expect(second.kill(ProcessSignal.sigkill), true);
        expect(await second.exitCode, -9);
        expect(events('runFinished'), isEmpty);
        heldResponse.complete();
      } else {
        await until(() => events('runFinished').isNotEmpty);
        expect(
          events('runFinished').single['answer'],
          'Parent verified external result',
        );
      }
      expect(modelCalls, 2);
      final replay = resumedJournalAtRequest!;
      expect(
        replay.map((row) => row['type']),
        containsAllInOrder([
          'runResumed',
          'toolProposed',
          'policyEvaluated',
          'policyEvaluated',
          'toolStarted',
          'toolFinished',
          'budgetReserved',
          'modelRequested',
        ]),
      );
      expect(
        replay
            .where((row) => row['type'] == 'policyEvaluated')
            .map((row) => row['phase']),
        ['proposal', 'execution'],
      );
      expect(terminalPoll, 11);
      expect(getCount, 11);
      expect(dispatches, 1);
      if (detached) {
        final result = await Process.run(_binary, [
          'tasks',
          'status',
          initial['taskId'] as String,
          '--session',
          session,
          '--store',
          store.path,
        ]);
        expect(result.exitCode, 0, reason: '${result.stderr}');
        final task = jsonDecode(result.stdout as String) as Json;
        expect(task['state'], 'succeeded');
        expect(task['pollCount'], 11);
        expect(task['nextPollAt'], isNull);
        expect(task['external']['data']['artifacts'], ['verification.txt']);
        expect(task['answer'], 'verified external result');
      }
      expect(watch.statSync().mode & 0x1ff, 0x180);
      expect(watchRow()['watch']['active'], false);
      if (interruptResume) {
        // The ledger was projected before model execution. Recovery must
        // tolerate an unacknowledged watch after the daemon is killed.
        expect(watchRow()['wakes'], hasLength(1));
      }
      if (!interruptResume) {
        if (hold == _WriterHold.live) {
          await until(() => (watchRow()['wakes'] as List).isEmpty);
        }
        await resumedClient.call('daemon.stop');
        expect(
          await second.exitCode.timeout(const Duration(seconds: 10)),
          0,
          reason: output.toString(),
        );
        if (pendingWake != null) {
          // Simulate a shutdown between the durable result and wake cleanup.
          watch.writeAsStringSync(jsonEncode(pendingWake), flush: true);
        }
      }
      // Recreate the file boundary after the workspace rule committed but
      // before the killed automatic continuation could record its decision.
      final operation = newId();
      if (interruptResume && hold == null) {
        final rules = RuleStore(
          Directory(p.join(store.path, 'policy')),
          workspace.path,
        );
        final writer = await SessionWriter.open(journal);
        final call = {
          'runId': resume['runId'],
          'toolCallId': newId(),
          'name': 'write_file',
          'arguments': {'path': 'proof.txt', 'content': 'value'},
        };
        final rule = {
          'effect': 'allow',
          'role': 'coding',
          'tool': 'write_file',
          'toolMajor': 1,
          'scope': {'kind': 'path', 'path': 'proof.txt', 'match': 'exact'},
          'source': 'approval',
          'sessionId': session,
          'toolCallId': call['toolCallId'],
        };
        try {
          writer.record({...call, 'type': 'approvalRequested'});
          writer.record({
            ...call,
            'type': 'workspaceGrantRequested',
            'operationId': operation,
            'grant': 'workspace',
            'approved': true,
            'ruleSource': rules.identity,
            'grantFingerprint': RuleStore.grantFingerprint(rule),
          });
          rules.add(rule, operation);
        } finally {
          writer.close();
        }
      }
      int? scheduleLock;
      void releaseScheduleLock() {
        if (scheduleLock case final lock?) closeGraphLock(lock);
        scheduleLock = null;
      }

      addTearDown(releaseScheduleLock);
      if (detached) {
        final directory = p.join(store.path, 'schedules');
        scheduleLock = lockGraphDirectory(directory);
        final index = File(p.join(directory, 'index.json'));
        final saved = jsonDecode(index.readAsStringSync()) as Json;
        final records = (saved['schedules'] as List).cast<Json>();
        // A journal has been published, but its ID was not saved to the index.
        final row = records.singleWhere(
          (row) => row['id'] == completedSchedule,
        );
        row['lastSessionId'] = null;
        row['lastExitCode'] = null;
        row['lastStatus'] = 'running';
        // Let an independent schedule come due during the simulated downtime.
        records.singleWhere(
          (row) => row['id'] == startupSchedule,
        )['nextFireAt'] = DateTime.now()
            .toUtc()
            .toIso8601String();
        index.writeAsStringSync(jsonEncode(saved), flush: true);
      }
      if (hold == _WriterHold.recovery) await holdWriter();
      final (third, finalClient) = await start();
      if (detached) {
        await until(
          () => output.toString().contains('could not reconcile schedules'),
        );
        releaseScheduleLock();
        // No schedule RPC is sent before the daemon is observed firing it.
        await until(
          () => SessionStore(store).list().any((dir) {
            final rows = Session.history(dir).toList();
            return rows.firstOrNull?['schedule']?['id'] == startupSchedule &&
                rows.any((row) => row['type'] == 'runFinished');
          }),
        );
      }
      if (pausedSchedule != null) {
        final schedules = (await finalClient.call('schedule.list') as List)
            .cast<Json>();
        final kept = schedules.singleWhere(
          (row) => row['id'] == pausedSchedule,
        );
        final completed = schedules.singleWhere(
          (row) => row['id'] == completedSchedule,
        );
        expect(completed['lastSessionId'], latestScheduledSession);
        expect(completed['lastStatus'], 'interrupted');
        final resultJournal = Directory(
          p.join(store.path, latestScheduledSession!),
        );
        expect(Session.history(resultJournal).first['schedule'], {
          'id': completedSchedule,
          'occurrence': 2,
        });
        expect(
          kept,
          allOf(
            containsPair('id', pausedSchedule),
            containsPair('paused', true),
            containsPair('runs', 0),
            containsPair('nextFireAt', null),
          ),
        );
      }
      final tasks =
          await finalClient.call('task.list', {'sessionId': session}) as List;
      expect(tasks.single['watch']['active'], false);
      if (interruptResume) {
        if (hold == _WriterHold.recovery) {
          final row = await expectWakeHeld(finalClient, resumed: true);
          expect(resume['externalWakeIds'], [
            (row['wakes'] as List).single['id'],
          ]);
          releaseWriter();
        }
        await until(() => events('runFinished').isNotEmpty);
        expect(
          events('runFinished').single,
          allOf(
            containsPair('requestId', resume['requestId']),
            containsPair('reason', 'externalResumeInterrupted'),
            containsPair('status', 'interrupted'),
            containsPair('interventionRequired', true),
          ),
        );
        expect(events('modelAttemptAborted'), hasLength(1));
        final readyFrame = await finalClient
            .events({'sessionId': session})
            .firstWhere((frame) => frame['kind'] == 'ready')
            .timeout(const Duration(seconds: 5));
        expect(
          readyFrame['externalIntervention'],
          containsPair('requestId', resume['requestId']),
        );
      }
      // Cleanup is driven by the daemon's sweep. Observe a full poll interval
      // after it clears the wake to catch any duplicate dispatch or resume.
      await until(() => (watchRow()['wakes'] as List).isEmpty);
      await Future<void>.delayed(const Duration(milliseconds: cycleMs));
      expect(events('runResumed'), hasLength(1));
      expect(events('runFinished'), hasLength(1));
      expect(modelCalls, 2);
      expect(getCount, 11);
      expect(watchRow()['wakes'], isEmpty);
      await finalClient.call('daemon.stop');
      expect(await third.exitCode, 0, reason: output.toString());
      if (interruptResume && hold == null) {
        final (fourth, restarted) = await start();
        await restarted.call('task.list', {'sessionId': session});
        await restarted.call('daemon.stop');
        expect(await fourth.exitCode, 0);
        expect(
          events(
            'approvalDecided',
          ).where((row) => row['operationId'] == operation).single,
          allOf(
            containsPair('approved', true),
            containsPair('recovered', true),
          ),
        );
        expect(events('runFinished'), hasLength(1));
        expect(File(p.join(workspace.path, 'proof.txt')).existsSync(), false);
        expect(dispatches, 1);
      }
      final settledWatch = watchRow();
      final terminalTask =
          File(
                p.join(
                  store.path,
                  'tasks',
                  settledWatch['parent'] as String,
                  'events.jsonl',
                ),
              )
              .readAsLinesSync()
              .map((line) => jsonDecode(line) as Json)
              .lastWhere((row) => row['state'] == 'succeeded');
      int offset(Object? value) =>
          DateTime.parse(value as String).difference(terminalAt).inMilliseconds;
      print(
        '${invalidConfig
            ? 'Failed resume diagnostic'
            : hold == null
            ? 'Production daemon'
            : 'Writer contention (${hold.name})'}: '
        '${detached ? 'reconnects=12 concurrent schedule runs=3 startup recovery runs=1' : 'restart recovery'} dispatches=$dispatches '
        'running polls=10 terminal poll=$terminalPoll, model calls before/during/after=1/0/1, '
        'terminal GET in ${terminalGetMs}ms, watch observation at ${offset(settledWatch['lastProgress'])}ms, '
        'task ledger row at ${offset(terminalTask['time'])}ms, journaled resumes=1 in ${journalResumeMs}ms, '
        'model resumed in ${modelResumeMs}ms, '
        'outcome=${interruptResume ? 'externalResumeInterrupted' : 'Parent verified external result'}, '
        'watch.active=false',
      );
      final timing =
          'terminal GET at ${terminalGetMs}ms, journal at ${journalResumeMs}ms, '
          'model endpoint at ${modelResumeMs}ms';
      if (hold == null && !invalidConfig) {
        expect(journalResumeMs, lessThan(cycleMs), reason: timing);
        expect(modelResumeMs, lessThan(cycleMs), reason: timing);
      }
    },
    skip: !providers.containsKey('openai')
        ? 'Requires the OpenAI Chat loopback fixture.'
        : !Platform.isMacOS,
  );
}
