import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';

import '../example/portable.dart' show ExampleStore;

void main() {
  late Directory directory;
  late Orchestrator runtime;
  late Orchestrator Function() openFile;
  late ExampleStore store;
  late String owner;
  late Map<String, TeamModel> clients;
  late Set<String> revoked;
  late Set<String> removed;
  late bool useRoleCallback;

  TaskRole registration(String target) {
    final client = clients[target];
    return TaskRole(
      name: target,
      model: 'fixture',
      instructions: 'Work on the shared queue independently.',
      tools: target == 'legacy'
          ? [...taskToolNames, 'ask_user']
          : ['team_work', 'read_file', ...taskToolNames, 'ask_user'],
      outputReserve: 64,
      createClient: (_, _, _) => client!,
    );
  }

  TaskScope scope({String? session, String mode = 'default'}) => TaskScope(
    sessionId: session ?? owner,
    runId: newId(),
    budget: TreeBudget(),
    environment: TaskEnvironment(
      model: () => throw StateError('Expected a named role'),
      permissionMode: mode,
      workspace: directory.path,
      tools: {...taskToolNames, teamWorkToolName, 'read_file', 'ask_user'},
      roles: [
        'alpha',
        'beta',
        'review',
        'legacy',
      ].where((role) => !removed.contains(role)).map(registration),
      currentTeamRole: !useRoleCallback
          ? null
          : (target) {
              final name = target.split(':').last;
              return revoked.contains(name) ? null : registration(name);
            },
    ),
  );

  Future<Orchestrator> openHosted() => Orchestrator.open(
    store,
    namespace: 'team-test',
    approvals: ApprovalCoordinator(),
  );

  setUp(() async {
    directory = Directory.systemTemp.createTempSync('harness-team-');
    store = ExampleStore();
    owner = newId();
    clients = {};
    revoked = {};
    removed = {};
    useRoleCallback = true;
    openFile = () => Orchestrator(
      Directory('${directory.path}/tasks'),
      approvals: ApprovalCoordinator(),
    );
    runtime = await openHosted();
  });

  tearDown(() async {
    await runtime.close();
    directory.deleteSync(recursive: true);
  });

  Future<Json> publish(String id, {List<String> dependencies = const []}) =>
      runtime.teamWork(scope(), {
        'action': 'publish',
        'id': id,
        'text': 'Produce the requested text.',
        'workers': ['subagent:alpha', 'subagent:beta'],
        'reviewer': 'subagent:review',
        'dependencies': dependencies,
      });

  Future<TaskRecord> start(String role, TeamModel model, {String? session}) {
    clients[role] = model;
    return runtime.dispatchAsync(
      scope(session: session),
      TaskRequest({
        'target': 'subagent:$role',
        'title': 'Team member $role',
        'prompt': 'Look for shared work.',
        'workspaceMode': 'inherit_readonly',
      }, defaultKey: newId()),
    );
  }

  Future<void> finish(TaskRecord task) => runtime.wait(task.owner, {
    'taskIds': [task.id],
  }, Cancellation());

  Json action(String name, {String? id, int? version, String? text}) => {
    'action': name,
    if (id != null) 'id': id,
    if (version != null) 'version': version,
    if (text != null) 'text': text,
  };

  Future<TeamModel> run(
    String role,
    List<Json> calls, {
    String? session,
  }) async {
    final model = TeamModel(calls);
    await finish(await start(role, model, session: session));
    return model;
  }

  test(
    'exclusive discovery, cancellation, versioning and bounded review',
    () async {
      await publish('first');
      await publish('dependent', dependencies: ['first']);
      final calls = [action('discover'), action('claim', id: 'first')];
      final alpha = TeamModel(calls, hold: true);
      final beta = TeamModel(calls, hold: true);
      final workers = await Future.wait([
        start('alpha', alpha),
        start('beta', beta),
      ]);
      await Future.wait([alpha.reported.future, beta.reported.future]);
      for (final model in [alpha, beta]) {
        expect(model.exposed, {'team_work', 'read_file'});
        expect(jsonEncode(model.results.first), isNot(contains('dependent')));
      }
      expect(
        [
          alpha,
          beta,
        ].where((m) => jsonEncode(m.results.last).contains('"version":1')),
        hasLength(1),
      );
      expect(
        [alpha, beta].where(
          (m) => jsonEncode(m.results.last).contains('teamItemUnavailable'),
        ),
        hasLength(1),
      );

      for (final task in workers) {
        await runtime.cancel(owner, task.id);
        await finish(task);
      }
      await runtime.close();
      runtime = await openHosted();

      final worked = await run('beta', [
        action('claim', id: 'first'),
        action('submit', id: 'first', version: 1, text: 'Stale'),
        action('submit', id: 'first', version: 2, text: 'First draft'),
        action('approve', id: 'first', version: 2),
      ]);
      expect(jsonEncode(worked.results[1]), contains('staleTeamVersion'));
      expect(jsonEncode(worked.results[2]), contains('First draft'));
      expect(
        jsonEncode(worked.results[3]),
        contains('teamIndependentReviewerRequired'),
      );
      final sentBack = await run('review', [
        action('return', id: 'first', version: 2, text: 'Revise the draft.'),
      ]);
      expect(jsonEncode(sentBack.results.single), contains('returned'));
      await run('alpha', [
        action('claim', id: 'first'),
        action('submit', id: 'first', version: 3, text: 'Final draft'),
      ]);
      final approved = await run('review', [
        action('approve', id: 'first', version: 2),
        action('approve', id: 'first', version: 3),
      ]);
      expect(jsonEncode(approved.results.first), contains('staleTeamVersion'));
      expect(jsonEncode(approved.results.last), contains('approved'));
      final done = await runtime.teamWork(scope(), action('accepted'));
      expect(done['accepted'], [containsPair('output', 'Final draft')]);
      expect(
        jsonEncode(await runtime.teamStatus(owner)),
        isNot(contains('First draft')),
      );
      expect(
        jsonEncode((await run('alpha', [action('discover')])).results.single),
        contains('dependent'),
      );
      expect((await runtime.teamStatus(newId())), isEmpty);
    },
  );

  test(
    'same-role inbox uses one lease and redelivers unacknowledged messages',
    () async {
      await runtime.close();
      runtime = openFile();
      final send = {
        'action': 'send',
        'peer': 'subagent:beta',
        'key': 'notice',
        'text': 'Work ready',
      };
      final sender = await run('alpha', [send, send]);
      expect(sender.results.first, sender.results.last);
      final receiverA = TeamModel([action('inbox')], hold: true);
      final receiverB = TeamModel([action('inbox')], hold: true);
      await Future.wait([start('beta', receiverA), start('beta', receiverB)]);
      await Future.wait([receiverA.reported.future, receiverB.reported.future]);
      final deliveries = [
        receiverA,
        receiverB,
      ].where((m) => jsonEncode(m.results.single).contains('Work ready'));
      expect(deliveries, hasLength(1));
      final received = deliveries.single.results.single['messages'] as List;
      final id = (received.single as Json)['id'] as String;

      // Reopen once for a receiver that persists its text processing receipt,
      // then ends between recording that result and acknowledging delivery.
      await runtime.close();
      runtime = openFile();
      final processed = await run('beta', [
        action('inbox'),
        action('process', id: id, text: 'The business result'),
      ]);
      expect(
        jsonEncode(processed.results.last),
        contains('The business result'),
      );
      final other = await run('beta', [action('inbox')], session: newId());
      expect(other.results.single['messages'], isEmpty);
      await runtime.close();
      runtime = openFile();
      final replay = await run('alpha', [send]);
      expect(replay.results.single, sender.results.first);
      final restarted = await run('beta', [
        action('ack', id: id),
        action('inbox'),
        action(
          'process',
          id: id,
          text: 'Duplicate should not replace the receipt',
        ),
        action('ack', id: id),
        action('ack', id: id),
        action('inbox'),
      ]);
      expect(jsonEncode(restarted.results[0]), contains('unknownTeamMessage'));
      final redelivered =
          (restarted.results[1]['messages'] as List).single as Json;
      expect(redelivered['id'], id);
      expect(redelivered['processing'], processed.results.last['processing']);
      expect(restarted.results[2], processed.results.last);
      expect(restarted.results[3], restarted.results[4]);
      expect(restarted.results[5]['messages'], isEmpty);
      final journal = File('${runtime.tasks.directory.path}/team.jsonl')
          .readAsLinesSync()
          .map((line) => (jsonDecode(line) as Json)['teamEvent'] as Json);
      expect(
        journal.where((event) => event.containsKey('message')),
        hasLength(1),
      );
      expect(
        journal.where((event) => event.containsKey('deliveries')),
        hasLength(3),
      );
      expect(
        journal.where((event) => event.containsKey('processing')),
        hasLength(1),
      );
      expect(journal.where((event) => event.containsKey('ack')), hasLength(1));
    },
  );

  test('discovery fences a revoked inbox holder before restoration', () async {
    final sent = await run('alpha', [
      {
        'action': 'send',
        'peer': 'subagent:beta',
        'key': 'notice',
        'text': 'Work ready',
      },
    ]);
    final id = sent.results.single['messageId'];
    final receiver = TeamModel([action('inbox')], hold: true);
    final old = await start('beta', receiver);
    await receiver.reported.future;
    revoked.add('beta');
    await run('alpha', [action('discover')]);
    expect(runtime.statusFor(owner, old.id)['state'], 'cancelled');
    revoked.remove('beta');
    final next = await run('beta', [action('inbox')]);
    expect((next.results.single['messages'] as List).single['id'], id);
  });

  test('request and response objects cannot rewrite the ledger', () async {
    final legacy = await run('legacy', []);
    expect(legacy.exposed, {...taskToolNames, 'ask_user'});
    await publish('prerequisite');
    final dependencies = ['prerequisite'];
    final published = await publish('blocked', dependencies: dependencies);
    dependencies.clear();
    published['state'] = 'approved';
    final status = await runtime.teamStatus(owner);
    status.singleWhere((row) => row['id'] == 'blocked')['state'] = 'approved';
    final discovered = await run('alpha', [action('discover')]);
    expect(jsonEncode(discovered.results.single), isNot(contains('blocked')));
    final accepted = await runtime.teamWork(scope(), action('accepted'));
    expect(accepted['accepted'], isEmpty);
    await runtime.close();
    runtime = await openHosted();
    expect(await runtime.teamStatus(owner), [
      containsPair('state', 'open'),
      containsPair('state', 'open'),
    ]);
  });

  test('hosted writer isolation, plan and role revocation', () async {
    await expectLater(openHosted(), throwsA(isA<SessionBusy>()));
    await publish('work');
    await expectLater(
      runtime.teamWork(scope(mode: 'plan'), action('claim', id: 'work')),
      throwsA(isA<ToolFailure>()),
    );
    final model = TeamModel([action('claim', id: 'work')], hold: true);
    final task = await start('alpha', model);
    await model.reported.future;
    revoked.add('alpha');
    expect(
      () => runtime.tasks.update(task.id, {
        'target': 'subagent:review',
        'roleBinding': 'forged',
      }),
      throwsStateError,
    );
    expect(
      () => runtime.tasks.transition(task.id, TaskState.succeeded),
      throwsStateError,
    );
    final discovered = await run('beta', [action('discover')]);
    expect(jsonEncode(discovered.results.single), contains('work'));
    await finish(task);
    expect(runtime.statusFor(owner, task.id)['state'], 'cancelled');
    final next = await run('beta', [action('claim', id: 'work')]);
    expect(jsonEncode(next.results.single), contains('"version":2'));
  });
  test(
    'removed member is reconciled by discovery without a callback',
    () async {
      useRoleCallback = false;
      await publish('work');
      final worker = TeamModel([action('claim', id: 'work')], hold: true);
      final old = await start('alpha', worker);
      await worker.reported.future;
      removed.add('alpha');
      final replacement = await run('beta', [
        action('discover'),
        action('claim', id: 'work'),
        action('submit', id: 'work', version: 2, text: 'Replacement'),
      ]);
      expect(jsonEncode(replacement.results.first), contains('work'));
      expect(jsonEncode(replacement.results.last), contains('Replacement'));
      expect(runtime.statusFor(owner, old.id)['state'], 'cancelled');
      expect(
        () => runtime.tasks.update(old.id, {'output': 'late'}),
        throwsStateError,
      );
    },
  );

  test(
    'revoked registration cannot perform a previously exposed file read',
    () async {
      File(
        '${directory.path}/example.txt',
      ).writeAsStringSync('Read should be fenced');
      final model = TeamModel([
        {'tool': 'read_file', 'path': 'example.txt'},
      ], beforeCall: () => revoked.add('alpha'));
      final task = await start('alpha', model);
      await finish(task);
      expect(model.exposed, contains('read_file'));
      expect(runtime.statusFor(owner, task.id)['state'], 'cancelled');
      expect(
        jsonEncode(model.results),
        isNot(contains('Read should be fenced')),
      );
    },
  );
}

class TeamModel implements ModelClient {
  TeamModel(this.calls, {this.hold = false, this.beforeCall});
  final void Function()? beforeCall;
  final List<Json> calls;
  final bool hold;
  final reported = Completer<void>();
  final results = <Json>[];
  Set<String> exposed = {};
  int _step = 0;

  @override
  String get adapter => 'fixture';

  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> tools,
    Cancellation cancellation,
  ) async* {
    exposed = tools.keys.toSet();
    if (_step > 0) {
      final result = history.last['result'];
      results.add(result is Json ? result : {'result': result});
    }
    if (_step < calls.length) {
      beforeCall?.call();
      final call = {...calls[_step++]};
      final tool = call.remove('tool') as String? ?? 'team_work';
      yield CallFragment(0, jsonEncode(call), name: tool, id: newId());
      yield AttemptCompleted('toolUse', 'tool_calls');
      return;
    }
    reported.complete();
    if (hold) await cancellation.signal;
    yield TextDelta('Finished');
    yield AttemptCompleted('endTurn', 'stop');
  }
}
