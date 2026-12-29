@Timeout(Duration(minutes: 2))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/durable.dart';
import 'package:flutter_agent_harness/engine.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:flutter_agent_harness/runtime.dart' show newId;
import 'package:harness_cli/src/app/catalog.dart';
import 'package:harness_cli/src/app/config.dart';
import 'package:harness_cli/src/app/host.dart';
import 'package:harness_cli/src/app/l10n.dart';
import 'package:harness_cli/src/app/providers.dart' show providers;
import 'package:harness_cli/src/app/tool_summary.dart';
import 'package:harness_cli/src/daemon/transport.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late String binary;
  Directory? build;
  setUpAll(() async {
    final compiled = Platform.environment['HARNESS_ACCEPTANCE_BINARY'];
    if (compiled != null) {
      binary = compiled;
      return;
    }
    build = Directory.systemTemp.createTempSync('harness-subagent-build-');
    binary = p.join(
      build!.path,
      Platform.isWindows ? 'harness.exe' : 'harness',
    );
    final compile = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'exe',
      'bin/harness.dart',
      '-o',
      binary,
    ]);
    expect(compile.exitCode, 0, reason: '${compile.stdout}\n${compile.stderr}');
  });
  tearDownAll(() => build?.deleteSync(recursive: true));

  test(
    'task dispatch reports success only for completed work that succeeded',
    () {
      expect(
        describeTool('task_dispatch', {}, {
          'status': 'completed',
          'state': 'succeeded',
        }, Lang.en).ok,
        isTrue,
      );
      expect(
        describeTool('task_dispatch', {}, {
          'status': 'completed',
          'state': 'failed',
        }, Lang.en).ok,
        isFalse,
      );
      expect(
        describeTool('task_dispatch', {}, {'status': 'denied'}, Lang.en).ok,
        isFalse,
      );
    },
  );

  test('autonomous work and peer mail through the compiled daemon', () async {
    final fixture = await Fixture.start(
      binary,
      prepare: (fixture) async {
        final config = jsonDecode(fixture.config.readAsStringSync()) as Json;
        final roles = config['subagentRoles'] as Json;
        for (final name in ['alpha', 'beta', 'teamreview']) {
          roles[name] = {
            'model': 'fixture/child',
            'instructions': 'Use the team work tool for your role.',
            'tools': ['team_work', 'task_dispatch', 'task_message', 'ask_user'],
          };
        }
        fixture.config.writeAsStringSync(jsonEncode(config));
      },
    );
    final watch = Stopwatch()..start();
    fixture.teamParent['publish work'] = {
      'action': 'publish',
      'id': 'fact',
      'text': 'Produce a fact.',
      'workers': ['subagent:alpha', 'subagent:beta'],
      'reviewer': 'subagent:teamreview',
    };
    expect(await fixture.turn('publish work'), containsPair('state', 'open'));

    Future<Json> member(String name, String label, List<Json> calls) async {
      fixture.teamChild[name] = calls;
      fixture.dispatches[label] = {
        ...Fixture.request(label, label),
        'target': 'subagent:$name',
      };
      return fixture.turn(label);
    }

    final work = await member('alpha', 'discover a fact', [
      {'action': 'discover'},
      {'action': 'claim', 'id': 'fact'},
      {
        'action': 'submit',
        'id': 'fact',
        'version': 1,
        'text': 'Alpha is amber.',
      },
      {
        'action': 'send',
        'peer': 'subagent:beta',
        'key': 'fact',
        'text': 'Fact ready.',
      },
    ]);
    expect(work['state'], 'succeeded');
    expect(
      jsonDecode(work['output']),
      containsPair('messageId', isA<String>()),
    );
    await fixture.restart();
    final mail = await member('beta', 'read inbox', [
      {'action': 'inbox'},
      {'action': 'ack'},
      {'action': 'inbox'},
    ]);
    expect(jsonDecode(mail['output']), {'messages': []});
    final same = await member('alpha', 'repeat send', [
      {
        'action': 'send',
        'peer': 'subagent:beta',
        'key': 'fact',
        'text': 'Fact ready.',
      },
    ]);
    expect(same['output'], work['output']);
    final verdict = await member('teamreview', 'review fact', [
      {'action': 'discover'},
      {'action': 'approve', 'id': 'fact', 'version': 1},
      {'action': 'inspect', 'id': 'fact'},
      {'action': 'approve', 'id': 'fact', 'version': 1},
    ]);
    expect(jsonDecode(verdict['output']), containsPair('state', 'approved'));
    final items = await fixture.client.call('task.team', {
      'sessionId': fixture.session,
    });
    expect(items, [
      {
        'id': 'fact',
        'state': 'approved',
        'version': 1,
        'output': 'Alpha is amber.',
      },
    ]);
    final log = File(p.join(fixture.store.path, 'tasks', 'team.jsonl'));
    final events = log
        .readAsLinesSync()
        .map((line) => (jsonDecode(line) as Json)['teamEvent'])
        .whereType<Json>();
    expect(events.where((row) => row.containsKey('message')), hasLength(1));
    expect(events.where((row) => row.containsKey('deliveries')), hasLength(1));
    expect(events.where((row) => row.containsKey('ack')), hasLength(1));
    fixture.reportTeamMetrics('autonomous', watch, accepted: 1, duplicates: 0);
  });

  test('ordinary dispatch baseline for independent acceptance', () async {
    final fixture = await Fixture.start(binary);
    final elapsed = Stopwatch()..start();
    Future<Json> dispatch(String key, String prompt, {bool review = false}) {
      final label = 'team baseline turn ${fixture.dispatches.length}';
      fixture.dispatches[label] = {
        ...Fixture.request(key, prompt),
        if (review) 'target': 'subagent:verifier',
      };
      return fixture.turn(label);
    }

    final alpha = await dispatch('alpha', 'team produce alpha');
    final replay = await dispatch('alpha', 'team produce alpha');
    expect(replay['taskId'], alpha['taskId']);
    final duplicate = await dispatch(
      'second alpha claim',
      'team produce alpha',
    );
    expect(duplicate['taskId'], isNot(alpha['taskId']));
    final beta = await dispatch('beta', 'team produce beta');
    Future<Json> review(String key, Json work) => dispatch(
      key,
      'team verdict ${jsonEncode(work['output'])}',
      review: true,
    );
    final acceptedAlpha = await review('review alpha', alpha);
    final rejectedBeta = await review('review beta', beta);
    expect(jsonDecode(acceptedAlpha['output'])['decision'], 'approve');
    expect(jsonDecode(rejectedBeta['output'])['decision'], 'return');
    final fixed = await dispatch('fix beta', 'team produce beta revised');
    expect(
      jsonDecode((await review('review fix', fixed))['output'])['decision'],
      'approve',
    );
    final rows =
        await fixture.client.call('task.list', {'sessionId': fixture.session})
            as List;
    expect(rows, hasLength(7));
    expect(fixture.counts['team produce alpha'], [2, 0]);
    // Ordinary receipts expose task outputs, with no authoritative acceptance
    // view that excludes the rejected result and duplicate claim.
    expect(rows.where((row) => row['output'] == 'beta=wrong'), hasLength(1));
    expect(rows.every((row) => !row.containsKey('workItem')), isTrue);
    fixture.reportTeamMetrics('ordinary', elapsed, accepted: 2, duplicates: 1);
  });

  test('controlled work items through compiled daemon and restart', () async {
    final fixture = await Fixture.start(binary);
    final elapsed = Stopwatch()..start();
    Future<Json> run(Json args) {
      final label = 'team controlled turn ${fixture.dispatches.length}';
      fixture.dispatches[label] = args;
      return fixture.turn(label);
    }

    final claimAlpha = Fixture.work('alpha', 'claim', 'team produce alpha');
    final alpha = await run(claimAlpha);
    for (var attempt = 0; attempt < 2; attempt++) {
      expect((await run(claimAlpha))['taskId'], alpha['taskId']);
    }
    final beta = await run(Fixture.work('beta', 'claim', 'team produce beta'));
    final alphaReview = await run(Fixture.work('alpha', 'review', null, alpha));
    final betaReview = await run(Fixture.work('beta', 'review', null, beta));
    expect(alphaReview['workItemReview']['decision'], 'approve');
    expect(betaReview['workItemReview'], {
      'decision': 'return',
      'reason': 'Expected blue',
    });
    final rework = Fixture.work(
      'beta',
      'rework',
      'team produce beta revised',
      betaReview,
    );
    final fixed = await run(rework);
    final fixedReview = await run(Fixture.work('beta', 'review', null, fixed));
    expect(fixedReview['workItemReview']['decision'], 'approve');
    final summary = await fixture.workItems();
    expect((summary['accepted'] as List).map((row) => row['output']), [
      'alpha=amber',
      'beta=blue',
    ]);
    final items = (summary['workItems'] as List).cast<Json>();
    expect(items[0], containsPair('assignee', 'subagent:recall'));
    expect(items[0]['receipts'], hasLength(2));
    expect(items[1], containsPair('round', 2));
    expect(items[1]['receipts'], hasLength(4));
    expect(fixture.counts['team produce alpha'], [1, 0]);
    fixture.reportTeamMetrics(
      'controlled',
      elapsed,
      accepted: 2,
      duplicates: 0,
    );

    final childRequests = fixture.counts.values.fold<int>(
      0,
      (sum, n) => sum + n[0],
    );
    await fixture.restart();
    expect(await fixture.workItems(), summary);
    expect((await run(claimAlpha))['taskId'], alpha['taskId']);
    expect((await run(rework))['taskId'], fixed['taskId']);
    expect(
      await run(Fixture.work('beta', 'review', null, beta)),
      containsPair('reason', 'staleWorkItemVersion'),
    );
    fixture.workItemLists.add('team summary');
    expect(await fixture.turn('team summary'), summary);
    expect(
      fixture.counts.values.fold<int>(0, (sum, n) => sum + n[0]),
      childRequests,
    );
  });

  test(
    'compiled daemon restores a returned version without accepting it',
    () async {
      final fixture = await Fixture.start(binary);
      fixture.dispatches['team rejected claim'] = Fixture.work(
        'beta',
        'claim',
        'team produce beta',
      );
      final work = await fixture.turn('team rejected claim');
      final args = Fixture.work('beta', 'review', null, work);
      fixture.dispatches['team return decision'] = args;
      final decision = await fixture.turn('team return decision');
      expect(decision['workItemReview'], {
        'decision': 'return',
        'reason': 'Expected blue',
      });
      final before = await fixture.workItems();
      expect(before['accepted'], isEmpty);
      final item = (before['workItems'] as List).single;
      expect(item, containsPair('state', 'returned'));
      expect(item, containsPair('nextAction', 'rework'));

      await fixture.restart();
      expect(await fixture.workItems(), before);
      fixture.dispatches['team return replay'] = args;
      expect(await fixture.turn('team return replay'), decision);
      expect(fixture.counts['team produce beta'], [1, 0]);
      expect(fixture.counts.values, hasLength(2));
      expect(fixture.counts.values, everyElement([1, 0]));
    },
  );

  test(
    'compiled daemon preserves a controlled wait after reviewer revocation',
    () async {
      late Json receipt;
      final fixture = await Fixture.start(
        binary,
        prepare: (fixture) async {
          fixture.dispatches['team paused'] = Fixture.work(
            'alpha',
            'claim',
            'team produce alpha',
          );
          receipt = await fixture.seedPausedDispatch('team paused');
        },
      );
      final journal = Directory(p.join(fixture.store.path, fixture.session));
      final before = Session.history(journal).toList();
      expect(before.last, containsPair('reason', 'awaitingTasks'));
      final original = fixture.config.readAsStringSync();
      final revoked = jsonDecode(original) as Json;
      (revoked['subagentRoles'] as Json).remove('verifier');
      fixture.config.writeAsStringSync(jsonEncode(revoked));
      await expectLater(
        fixture.submitTurn('', resume: true),
        throwsA(isA<DaemonError>()),
      );
      expect(Session.history(journal).toList(), before);
      expect(fixture.counts['team produce alpha'], [1, 0]);
      fixture.config.writeAsStringSync(original);
      final restored = await fixture.submitTurn('', resume: true);
      expect(restored['status'], 'completed');
      expect(jsonDecode(restored['answer']), receipt);
      expect(fixture.counts['team produce alpha'], [1, 0]);
    },
  );

  test('fresh dispatch needs a second file read after restart', () async {
    final fixture = await Fixture.start(binary);
    final initial = await fixture.turn('fresh alpha');
    expect(initial['output'], 'alpha=amber');
    expect(initial, isNot(contains('subagentSessionId')));
    await expectLater(
      fixture.client.call('task.message', {
        'sessionId': fixture.session,
        'taskId': initial['taskId'],
        'text': 'recall alpha',
      }),
      throwsA(predicate((error) => error.toString().contains('taskNotActive'))),
    );
    expect((await fixture.turn('fresh beta'))['output'], 'beta=blue');
    await fixture.restart();
    final fresh = await fixture.turn('fresh recall alpha');
    expect(fresh['taskId'], isNot(initial['taskId']));
    expect(fresh['output'], 'alpha=amber');
    expect(fixture.counts['recall alpha'], [2, 1]);
    expect(fixture.parentRequests['fresh recall alpha'], 2);
    expect(fresh['progress'], {'completedTools': 1});
    print('Fresh follow-up: 2 parent + 2 child requests, 1 child read_file');
  });

  test(
    'compiled daemon preserves a durable wait when its role is removed',
    () async {
      late Json receipt;
      final fixture = await Fixture.start(
        binary,
        prepare: (fixture) async {
          fixture.dispatches['open alpha'] = {
            ...Fixture.request('alpha/open', 'alpha'),
            'openSession': true,
          };
          receipt = await fixture.seedPausedDispatch('open alpha');
        },
      );
      expect(receipt, containsPair('output', 'alpha=amber'));
      final journal = Directory(p.join(fixture.store.path, fixture.session));
      final before = Session.history(journal).toList();
      expect(before.last, containsPair('reason', 'awaitingTasks'));
      final original = fixture.config.readAsStringSync();
      final revoked = (jsonDecode(original) as Json)..remove('subagentRoles');
      fixture.config.writeAsStringSync(jsonEncode(revoked));
      await expectLater(
        fixture.submitTurn('', resume: true),
        throwsA(isA<DaemonError>()),
      );
      expect(Session.history(journal).toList(), before);
      expect(fixture.parentRequests['open alpha'], 1);
      expect(fixture.counts['alpha'], [2, 1]);
      final observed = await fixture.client.call('task.status', {
        'sessionId': fixture.session,
        'taskId': receipt['taskId'],
      });
      expect(observed, receipt);

      fixture.config.writeAsStringSync(original);
      final outcome = await fixture.submitTurn('', resume: true);
      expect(outcome, containsPair('status', 'completed'));
      expect(jsonDecode(outcome['answer']), receipt);
      expect(fixture.parentRequests['open alpha'], 2);
      expect(fixture.counts['alpha'], [2, 1]);
    },
  );

  test('durable follow-ups survive a compiled daemon restart', () async {
    final fixture = await Fixture.start(binary);
    fixture.dispatches.addAll({
      'open alpha': {
        ...Fixture.request('alpha/open', 'alpha'),
        'openSession': true,
      },
      'open beta': {
        ...Fixture.request('beta/open', 'beta'),
        'openSession': true,
      },
    });
    final alpha = await fixture.turn('open alpha');
    final beta = await fixture.turn('open beta');
    final a = alpha['subagentSessionId'] as String;
    final b = beta['subagentSessionId'] as String;
    expect(a, alpha['taskId']);
    expect(b, beta['taskId']);
    expect(a, isNot(b));
    expect(alpha['output'], 'alpha=amber');
    expect(beta['output'], 'beta=blue');
    expect(fixture.counts['alpha'], [2, 1]);
    expect(fixture.counts['beta'], [2, 1]);
    await fixture.restart();
    File(p.join(fixture.workspace.path, 'alpha')).writeAsStringSync('changed');
    File(p.join(fixture.workspace.path, 'beta')).writeAsStringSync('changed');
    fixture.dispatches.addAll({
      'follow alpha': {
        ...Fixture.request('alpha/follow', 'recall alpha'),
        'subagentSessionId': a,
      },
      'follow beta': {
        ...Fixture.request('beta/follow', 'recall beta'),
        'subagentSessionId': b,
      },
    });
    final nextAlpha = await fixture.turn('follow alpha');
    final nextBeta = await fixture.turn('follow beta');
    expect(nextAlpha, containsPair('output', 'alpha=amber'));
    expect(nextBeta, containsPair('output', 'beta=blue'));
    expect(nextAlpha, containsPair('state', 'succeeded'));
    expect(nextBeta, containsPair('state', 'succeeded'));
    expect(nextAlpha['taskId'], isNot(a));
    expect(nextBeta['taskId'], isNot(b));
    expect(nextAlpha['subagentSessionId'], a);
    expect(nextBeta['subagentSessionId'], b);
    expect(fixture.childContext['recall alpha'], contains('alpha=amber'));
    expect(fixture.childContext['recall alpha'], isNot(contains('beta')));
    expect(fixture.childContext['recall beta'], contains('beta=blue'));
    expect(fixture.childContext['recall beta'], isNot(contains('alpha')));
    for (final name in ['alpha', 'beta']) {
      expect(
        fixture.childContext['recall $name'],
        isNot(contains('open $name')),
      );
      expect(fixture.counts['recall $name'], [1, 0]);
      expect(fixture.parentRequests['follow $name'], 2);
    }
    expect(nextAlpha, isNot(contains('progress')));
    expect(nextBeta, isNot(contains('progress')));
    expect((await fixture.turn('follow alpha'))['taskId'], nextAlpha['taskId']);
    expect(fixture.counts['recall alpha'], [1, 0]);

    fixture.dispatches['conflict'] = {
      ...fixture.dispatches['follow alpha']!,
      'prompt': 'different request',
    };
    expect(
      await fixture.turn('conflict'),
      containsPair('reason', 'taskIdempotencyConflict'),
    );

    final other = p.basename(
      SessionStore(fixture.store).create(fixture.workspace).path,
    );
    expect(
      await fixture.turn('follow alpha', owner: other),
      containsPair('reason', 'unknownSubagentSession'),
    );

    final original = fixture.config.readAsStringSync();
    final changed = jsonDecode(original) as Json;
    changed['subagentRoles']['recall']['tools'] = [];
    fixture.config.writeAsStringSync(jsonEncode(changed));
    fixture.dispatches['revoked'] = {
      ...fixture.dispatches['follow alpha']!,
      'idempotencyKey': 'new after revocation',
    };
    expect(
      await fixture.turn('revoked'),
      containsPair('reason', 'subagentSessionBindingChanged'),
    );
    expect(
      await fixture.turn('follow alpha'),
      containsPair('reason', 'taskRoleChanged'),
    );
    fixture.config.writeAsStringSync(original);

    fixture.closures['close alpha'] = a;
    expect(await fixture.turn('close alpha'), {
      'subagentSessionId': a,
      'closed': true,
    });
    await fixture.restart();
    expect(
      await fixture.turn('revoked'),
      containsPair('reason', 'subagentSessionClosed'),
    );
    final tasks =
        await fixture.client.call('task.list', {'sessionId': fixture.session})
            as List;
    expect(tasks, hasLength(4));
    expect(
      tasks.singleWhere((row) => row['taskId'] == a),
      containsPair('state', 'succeeded'),
    );
    expect(fixture.counts, hasLength(4));
    print(
      'Durable follow-up per session: 2 parent + 1 child requests, 0 child read_file',
    );
  });
}

class Fixture {
  Fixture(this.root, this.binary);
  final String root, binary;
  late final workspace = Directory(p.join(root, 'workspace'))..createSync();
  late final store = Directory(p.join(root, 'store'));
  late final String session;
  late final config = File(p.join(root, 'config.json'));
  late final endpoint = DaemonEndpoint(store.path);
  late DaemonConnection client;
  Process? daemon;

  final counts = <String, List<int>>{};
  final dispatches = <String, Json>{};
  final teamParent = <String, Json>{};
  final teamChild = <String, List<Json>>{};
  final closures = <String, String>{};
  final workItemLists = <String>{};
  final parentRequests = <String, int>{};
  final childContext = <String, String>{};

  Future<void>? holdChild;
  static final useAnthropic = !providers.containsKey('openai');
  static const environment = {
    'SUBAGENT_FIXTURE': 'mock-provider-key',
    // Keep the seeded session and restarted daemon on the same budget.
    'ANTHROPIC_THINKING_BUDGET': '',
  };

  static Future<Fixture> start(
    String binary, {
    Future<void> Function(Fixture)? prepare,
  }) async {
    final temp = Directory.systemTemp.createTempSync('harness-subagent-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final root = temp.resolveSymbolicLinksSync();
    final f = Fixture(root, binary);
    File(p.join(f.workspace.path, 'alpha')).writeAsStringSync('amber');
    File(p.join(f.workspace.path, 'beta')).writeAsStringSync('blue');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      try {
        final body =
            jsonDecode(await utf8.decoder.bind(request).join()) as Json;
        if (useAnthropic) {
          expect(request.uri.path, '/v1/messages');
          expect(body['stream'], false);
        }
        if (body['model'] == 'child') await f.holdChild;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(f.reply(body)));
      } catch (error, stack) {
        Zone.current.handleUncaughtError(error, stack);
        request.response.statusCode = 500;
      } finally {
        await request.response.close();
      }
    });
    f.config.writeAsStringSync(
      jsonEncode({
        'schemaVersion': 2,
        'connections': {
          'fixture': {
            'protocol': useAnthropic ? 'anthropic' : 'openai',
            'baseUrl':
                'http://127.0.0.1:${server.port}${useAnthropic ? '' : '/v1'}',
            'apiKeyEnv': 'SUBAGENT_FIXTURE',
            'stream': false,
            'models': ['parent', 'child'],
          },
        },
        'subagentRoles': {
          'verifier': {
            'model': 'fixture/child',
            'instructions': 'Review the supplied result.',
            'tools': [],
          },
          'recall': {
            'model': 'fixture/child',
            'instructions': 'Report the requested fact.',
            'tools': ['read_file'],
          },
        },
      }),
    );
    final sessions = SessionStore(f.store);
    final dir = sessions.create(f.workspace);
    f.session = p.basename(dir.path);
    final local = DurableSession(dir, store: sessions);
    try {
      await local.setBudget(newId(), 100000, null, null);
    } finally {
      await local.close();
    }
    addTearDown(f.stop);
    await prepare?.call(f);
    await f.restart();
    return f;
  }

  // Seed a real paused turn without the daemon automatically resuming it.
  // The daemon opens the same file journals after the child has settled.
  Future<Json> seedPausedDispatch(String prompt) async {
    final engine = HarnessEngine(taskDirectory: store);
    final durable = DurableSession(
      Directory(p.join(store.path, session)),
      store: SessionStore(store),
      engine: engine,
    );
    final release = Completer<void>();
    holdChild = release.future;
    try {
      final catalog = Catalog(
        Settings(
          HarnessHost(
            IoTerminal(),
            Platform.operatingSystem,
            environment,
            workspace,
          ),
          {'--store': store.path, '--config': config.path},
        ),
      );
      final model = catalog.build(catalog.resolve('fixture/parent'));
      final result = await durable.submit(
        newId(),
        prompt,
        null,
        (_) async => false,
        client: model,
        taskEnvironment: (_, _, deadline) => TaskEnvironment(
          workspace: workspace.path,
          model: () => model,
          permissionMode: 'default',
          tools: {'read_file', ...taskToolNames},
          privatePaths: [config.path],
          roles: catalog.resolveSubagentRoles(),
          deadline: deadline,
        ),
      );
      expect(result.status, 'paused');
      final wait = (await durable.read()).pause!['taskWait'] as Json;
      final id = (wait['taskIds'] as List).single as String;
      release.complete();
      final runtime = engine.orchestrator!;
      await runtime
          .wait(session, wait, Cancellation())
          .timeout(const Duration(seconds: 10));
      return runtime.statusFor(session, id);
    } finally {
      if (!release.isCompleted) release.complete();
      holdChild = null;
      await durable.close();
      await engine.close();
    }
  }

  Future<void> stop() async {
    final process = daemon;
    if (process == null) return;
    daemon = null;
    process.kill();
    await process.exitCode.timeout(const Duration(seconds: 10));
  }

  Future<void> restart() async {
    if (daemon != null) {
      await client.call('daemon.stop');
      client.close();
      await daemon!.exitCode.timeout(const Duration(seconds: 10));
      daemon = null;
    }
    final output = StringBuffer();
    final process = daemon = await Process.start(binary, [
      'daemon',
      'serve',
      '--store',
      store.path,
    ], environment: environment);
    process.stdout.transform(utf8.decoder).listen(output.write);
    process.stderr.transform(utf8.decoder).listen(output.write);
    final limit = DateTime.now().add(const Duration(seconds: 10));
    while (!endpoint.file('daemon.json').existsSync()) {
      if (DateTime.now().isAfter(limit)) fail(output.toString());
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    client = await endpoint.ensureRunning(start: false);
    expect((await client.call('daemon.ping'))['pid'], process.pid);
    addTearDown(client.close);
  }

  Future<Json> turn(String text, {String? owner}) async {
    final result = await submitTurn(text, owner: owner);
    expect(result['answer'], isA<String>(), reason: result.toString());
    return jsonDecode(result['answer']) as Json;
  }

  Future<Json> submitTurn(
    String text, {
    String? owner,
    bool resume = false,
  }) async =>
      await client.call('session.turn', {
            'sessionId': owner ?? session,
            'requestId': newId(),
            'text': text,
            'cwd': workspace.path,
            'config': config.path,
            'model': 'fixture/parent',
            'permissionMode': 'default',
            'resume': resume,
            'images': [],
          })
          as Json;

  Json reply(Json body) {
    final turns = (body['messages'] as List).cast<Json>();
    // Anthropic groups adjacent messages and sends tool results as user blocks.
    final messages = useAnthropic
        ? [
            for (final turn in turns)
              for (final block in (turn['content'] as List).cast<Json>())
                switch ((turn['role'], block['type'])) {
                  ('user' || 'assistant', 'text') => {
                    'role': turn['role'],
                    'content': block['text'] as String,
                  },
                  ('user', 'tool_result') => {
                    'role': 'tool',
                    'content': block['content'] as String,
                  },
                  ('assistant', 'tool_use') => {
                    'role': 'assistant',
                    'content': null,
                  },
                  _ => throw StateError('Unexpected Anthropic block'),
                },
          ]
        : turns;
    final lastUser = messages.lastIndexWhere((row) => row['role'] == 'user');
    final user = messages[lastUser]['content'] as String;
    final results = messages
        .skip(lastUser + 1)
        .where((row) => row['role'] == 'tool');
    if (body['model'] == 'parent') {
      parentRequests.update(user, (value) => value + 1, ifAbsent: () => 1);
      if (results.isNotEmpty)
        return response(results.last['content'] as String);
      if (teamParent[user] case final args?) {
        return response(null, 'team_work', args);
      }
      if (workItemLists.contains(user)) {
        return response(null, 'task_list', {'workItems': true});
      }
      if (closures[user] case final id?) {
        return response(null, 'task_cancel', {'subagentSessionId': id});
      }
      return response(
        null,
        'task_dispatch',
        dispatches[user] ?? request(user, user.substring(6)),
      );
    }
    expect(body['model'], 'child');
    final count = counts.putIfAbsent(user, () => [0, 0]);
    count[0]++;
    final member = RegExp(r'^You are subagent:([a-z-]+)\.').firstMatch(user);
    if (teamChild[member?.group(1)] case final calls?) {
      expect(
        (body['tools'] as List).map(
          (tool) => useAnthropic ? tool['name'] : tool['function']['name'],
        ),
        ['team_work'],
      );
      if (results.length >= calls.length) {
        return response(results.last['content'] as String);
      }
      final args = {...calls[results.length]};
      if (args['action'] == 'approve' && results.isNotEmpty) {
        final prior = jsonDecode(results.last['content'] as String) as Json;
        if (prior['receipt'] case final String receipt) {
          expect(prior['output'], 'Alpha is amber.');
          args['receipt'] = receipt;
        }
      }
      if (args['action'] == 'inspect') {
        expect(
          jsonDecode(results.last['content'] as String)['reason'],
          'teamReviewEvidenceRequired',
        );
      }
      if (args['action'] == 'ack') {
        final inbox = jsonDecode(results.last['content'] as String) as Json;
        final message = (inbox['messages'] as List).single as Json;
        expect(message['text'], 'Fact ready.');
        args['id'] = message['id'];
      }
      return response(null, 'team_work', args);
    }
    if (user.startsWith('team produce ')) {
      if (user.contains('\n')) {
        final evidence = jsonDecode(user.split('\n').last) as Json;
        expect(evidence['deliverable'], 'beta=wrong');
        expect(evidence['feedback'], 'Expected blue');
      }
      return response(switch (user.split('\n').first) {
        'team produce alpha' => 'alpha=amber',
        'team produce beta' => 'beta=wrong',
        'team produce beta revised' => 'beta=blue',
        _ => throw StateError('Unexpected work prompt'),
      });
    }
    if (user.startsWith('Review the supplied deliverable')) {
      expect(body['tools'] ?? [], isEmpty);
      final evidence = jsonDecode(user.split('\n').last) as Json;
      return verdict(evidence['deliverable']);
    }
    if (user.startsWith('team verdict ')) {
      return verdict(jsonDecode(user.substring('team verdict '.length)));
    }
    final file = user.split(' ').last;
    if (results.isNotEmpty) {
      final result = jsonDecode(results.single['content']) as Json;
      return response('$file=${result['content']}');
    }
    final prior = messages
        .take(lastUser)
        .map((row) => row['content'])
        .whereType<String>()
        .join('\n');
    expect(
      messages.take(lastUser).map((row) => row['role']),
      isNot(contains('tool')),
    );
    childContext[user] = prior;
    if (prior.contains('$file=')) {
      return response(RegExp('$file=[a-z]+').stringMatch(prior)!);
    }
    count[1]++;
    return response(null, 'read_file', {'path': file});
  }

  Future<Json> workItems() async =>
      await client.call('task.workItems', {'sessionId': session}) as Json;

  static Json verdict(String deliverable) {
    final approved = deliverable != 'beta=wrong';
    return response(
      jsonEncode({
        'decision': approved ? 'approve' : 'return',
        'reason': approved ? 'Matches expected fact' : 'Expected blue',
      }),
    );
  }

  static Json work(String id, String action, String? prompt, [Json? receipt]) =>
      {
        ...request('unused', prompt ?? 'Review the work item.')
          ..remove('idempotencyKey'),
        if (action == 'review') 'target': 'subagent:verifier',
        'workItem': {
          'id': id,
          'action': action,
          if (action == 'claim') 'reviewer': 'subagent:verifier',
          if (receipt != null) ...{
            'taskId': receipt['taskId'],
            'sequence': receipt['sequence'],
          },
        },
      };

  void reportTeamMetrics(
    String label,
    Stopwatch elapsed, {
    required int accepted,
    required int duplicates,
  }) {
    final parent = parentRequests.values.fold(0, (sum, n) => sum + n);
    final child = counts.values.fold(0, (sum, count) => sum + count[0]);
    final requests = parent + child;
    print(
      'Team $label: accepted=$accepted duplicates=$duplicates '
      'elapsedMs=${elapsed.elapsedMilliseconds} parent=$parent child=$child '
      'inputTokens=${requests * 128} outputTokens=${requests * 16} cost=0',
    );
  }

  static Json request(String key, String prompt) => {
    'target': 'subagent:recall',
    'title': 'Recall fact',
    'prompt': prompt,
    'workspaceMode': 'inherit_readonly',
    'idempotencyKey': key,
    'wait': true,
  };

  static Json response(String? answer, [String? name, Json? args]) {
    if (useAnthropic) {
      return {
        'type': 'message',
        'role': 'assistant',
        'content': [
          if (name == null)
            {'type': 'text', 'text': answer}
          else
            {'type': 'tool_use', 'id': newId(), 'name': name, 'input': args},
        ],
        'stop_reason': name == null ? 'end_turn' : 'tool_use',
        'usage': {'input_tokens': 128, 'output_tokens': 16},
      };
    }
    return openAiResponse(answer, name, args);
  }

  static Json openAiResponse(String? answer, String? name, Json? args) => {
    'choices': [
      {
        'index': 0,
        'message': {
          'role': 'assistant',
          'content': answer,
          if (name != null)
            'tool_calls': [
              {
                'id': newId(),
                'type': 'function',
                'function': {'name': name, 'arguments': jsonEncode(args)},
              },
            ],
        },
        'finish_reason': name == null ? 'stop' : 'tool_calls',
      },
    ],
    'usage': {'prompt_tokens': 128, 'completion_tokens': 16},
  };
}
