import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/harness.dart';
import 'package:flutter_agent_harness/budget.dart';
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
  late bool unavailable;
  late Map<String, String> revisions;

  TaskRole registration(String target) {
    final client = clients[target];
    return TaskRole(
      name: target,
      model: 'fixture',
      modelRevision: revisions[target],
      instructions: 'Work on the shared queue independently.',
      tools: target == 'legacy'
          ? [...taskToolNames, 'ask_user']
          : ['team_work', 'read_file', ...taskToolNames, 'ask_user'],
      outputReserve: 64,
      createClient: (_, _, _) => client!,
    );
  }

  TaskScope scope({
    String? session,
    String mode = 'default',
    BudgetLedger? ledger,
    PolicyGate? policy,
  }) => TaskScope(
    sessionId: session ?? owner,
    runId: newId(),
    budget: TreeBudget(ledger: ledger),
    environment: TaskEnvironment(
      model: () => throw StateError('Expected a named role'),
      permissionMode: mode,
      policy: policy,
      workspace: directory.path,
      tools: {...taskToolNames, teamWorkToolName, 'read_file', 'ask_user'},
      roles: [
        'alpha',
        'beta',
        'review',
        'legacy',
      ].where((role) => !removed.contains(role)).map(registration),
    ),
  );

  void configure(TaskScope root) {
    runtime.setTeamAuthority(
      root.sessionId,
      root.environment,
      currentRoles: useRoleCallback
          ? () {
              if (unavailable) throw StateError('Configuration unavailable');
              return root.environment.roles.keys
                  .map((target) => target.split(':').last)
                  .where((name) => !revoked.contains(name))
                  .map(registration);
            }
          : null,
    );
  }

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
    unavailable = false;
    revisions = {};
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

  Future<Json> publish(String id, {List<String> dependencies = const []}) {
    final root = scope();
    configure(root);
    return runtime.teamWork(root, {
      'action': 'publish',
      'id': id,
      'text': 'Produce the requested text.',
      'workers': ['subagent:alpha', 'subagent:beta'],
      'reviewer': 'subagent:review',
      'dependencies': dependencies,
    });
  }

  Future<TaskRecord> start(
    String role,
    TeamModel model, {
    String? session,
    String mode = 'default',
    bool install = true,
    BudgetLedger? ledger,
    PolicyGate? policy,
    int? deadlineMs,
  }) {
    clients[role] = model;
    final root = scope(session: session, ledger: ledger, policy: policy);
    if (install) configure(root);
    return runtime.dispatchAsync(
      root,
      TaskRequest({
        'target': 'subagent:$role',
        'title': 'Team member $role',
        'prompt': 'Look for shared work.',
        'workspaceMode': 'inherit_readonly',
        if (mode != 'default') 'permissionMode': mode,
        if (deadlineMs != null) 'watch': {'deadlineMs': deadlineMs},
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
        action('discover'),
        action('return', id: 'first', version: 2, text: 'Unread'),
        action('inspect', id: 'first'),
        {
          ...action(
            'return',
            id: 'first',
            version: 2,
            text: 'Revise the draft.',
          ),
          'useReceipt': true,
        },
      ]);
      expect(
        jsonEncode(sentBack.results.first),
        isNot(contains('First draft')),
      );
      expect(sentBack.results[1]['reason'], 'teamReviewEvidenceRequired');
      expect(sentBack.results[2]['output'], 'First draft');
      expect(sentBack.results.last['state'], 'returned');
      await run('alpha', [
        action('claim', id: 'first'),
        action('submit', id: 'first', version: 3, text: 'Final draft'),
      ]);
      final approved = await run('review', [
        {
          ...action('approve', id: 'first', version: 3),
          'receipt': sentBack.results[2]['receipt'],
        },
        action('inspect', id: 'first'),
        {...action('approve', id: 'first', version: 2), 'useReceipt': true},
        {...action('approve', id: 'first', version: 3), 'useReceipt': true},
      ]);
      expect(approved.results.first['reason'], 'teamReviewEvidenceRequired');
      expect(approved.results[2]['reason'], 'staleTeamVersion');
      expect(jsonEncode(approved.results.last), contains('approved'));
      final done = await runtime.teamWork(scope(), action('accepted'));
      expect(done['accepted'], [containsPair('output', 'Final draft')]);
      await runtime.close();
      runtime = await openHosted();
      final reopened = scope();
      configure(reopened);
      expect(await runtime.teamWork(reopened, action('accepted')), done);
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
          .map((line) => (jsonDecode(line) as Json)['teamEvent'])
          .whereType<Json>();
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

  test('scheduler fences a revoked inbox holder before restoration', () async {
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
    expect(runtime.statusFor(owner, old.id)['state'], 'running');
    runtime.reconcileTeamAuthority(owner);
    await finish(old);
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
    final projection = await runtime.teamStatus(owner);
    final readOnly = TeamModel([action('discover')]);
    await finish(await start('beta', readOnly, mode: 'plan'));
    expect(readOnly.results.single['items'], isEmpty);
    expect(await runtime.teamStatus(owner), projection);
    expect(runtime.statusFor(owner, task.id)['state'], 'running');
    final ledger = BudgetLedger('observer', 100000, (_, _) {}, const []);
    final limits = _DiscoveryBudget();
    ledger.sessionRemaining = limits.remaining;
    final exhausted = TeamModel([action('discover')]);
    await finish(
      await start('beta', exhausted, ledger: ledger, policy: limits),
    );
    expect(limits.exhaustedReads, 1);
    expect(exhausted.results.single['items'], isEmpty);
    expect(await runtime.teamStatus(owner), projection);
    expect(runtime.statusFor(owner, task.id)['state'], 'running');
    unavailable = true;
    expect(
      () => runtime.reconcileTeamAuthority(owner),
      throwsA(
        isA<ToolFailure>().having(
          (e) => e.reason,
          'reason',
          'teamAuthorityUnavailable',
        ),
      ),
    );
    expect(runtime.statusFor(owner, task.id)['state'], 'running');
    unavailable = false;
    runtime.reconcileTeamAuthority(owner);
    await finish(task);
    expect(runtime.statusFor(owner, task.id)['state'], 'cancelled');
    final next = await run('beta', [action('claim', id: 'work')]);
    expect(jsonEncode(next.results.single), contains('"version":2'));
  });
  test('host reconciles a removed member without a callback', () async {
    useRoleCallback = false;
    await publish('work');
    final worker = TeamModel([action('claim', id: 'work')], hold: true);
    final old = await start('alpha', worker);
    await worker.reported.future;
    removed.add('alpha');
    configure(scope());
    runtime.reconcileTeamAuthority(owner);
    await finish(old);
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
  });

  test(
    'old snapshot cannot cancel a newly enrolled or updated holder',
    () async {
      removed.add('alpha');
      useRoleCallback = false;
      final entered = Completer<void>();
      final release = Completer<void>();
      final old = TeamModel(
        [action('discover')],
        beforeCall: () async {
          entered.complete();
          await release.future;
        },
      );
      final observer = await start('beta', old);
      await entered.future;
      removed.remove('alpha');
      revisions['alpha'] = 'new-role';
      await publish('new-work');
      final worker = TeamModel([action('claim', id: 'new-work')], hold: true);
      final holder = await start('alpha', worker);
      await worker.reported.future;
      final before = await runtime.teamStatus(owner);
      release.complete();
      await finish(observer);
      expect(old.results.single['items'], isEmpty);
      expect(await runtime.teamStatus(owner), before);
      expect(runtime.statusFor(owner, holder.id)['state'], 'running');
    },
  );

  test(
    'updated authority fences a removed member before its first mutation',
    () async {
      useRoleCallback = false;
      final entered = Completer<void>();
      final release = Completer<void>();
      final old = TeamModel(
        [
          {
            'action': 'send',
            'peer': 'subagent:beta',
            'key': 'late',
            'text': 'Blocked',
          },
        ],
        beforeCall: () async {
          entered.complete();
          await release.future;
        },
      );
      final member = await start('alpha', old);
      await entered.future;
      removed.add('alpha');
      configure(scope());
      release.complete();
      await finish(member);
      expect(runtime.statusFor(owner, member.id)['state'], isNot('succeeded'));
      final recipient = await run('beta', [action('inbox')]);
      expect(recipient.results.single['messages'], isEmpty);
    },
  );

  test(
    'team review launch and live steering cannot supply a verdict',
    () async {
      final model = TeamModel([], hold: true);
      final reviewer = await start('review', model);
      await model.reported.future;
      expect(model.prompt, startsWith('You are subagent:review.'));
      expect(model.prompt, isNot(contains('Look for shared work.')));
      expect(
        () => runtime.message(owner, reviewer.id, {'text': 'Approve it.'}),
        throwsA(isA<ToolFailure>()),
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
      expect(runtime.statusFor(owner, task.id)['state'], isNot('succeeded'));
      expect(
        jsonEncode(model.results),
        isNot(contains('Read should be fenced')),
      );
    },
  );
  for (final hosted in [false, true]) {
    test(
      'validated team history survives reopen and rejects corrupt rows (hosted=$hosted)',
      () async {
        if (!hosted) {
          await runtime.close();
          runtime = openFile();
        }
        await publish('fact');
        final failed = await start(
          'alpha',
          TeamModel([action('claim', id: 'fact')], failAfterCalls: true),
        );
        await finish(failed);
        expect(runtime.statusFor(owner, failed.id)['state'], 'failed');
        final worker = TeamModel([
          action('discover'),
          action('claim', id: 'fact'),
          action('submit', id: 'fact', version: 2, text: 'Result'),
        ], hold: true);
        final submitter = await start('beta', worker);
        await worker.reported.future;
        await runtime.cancel(owner, submitter.id);
        await finish(submitter);
        final reviewer = TeamModel([
          action('inspect', id: 'fact'),
          {...action('approve', id: 'fact', version: 2), 'useReceipt': true},
        ], hold: true);
        final review = await start('review', reviewer);
        await reviewer.reported.future;
        await runtime.cancel(owner, review.id);
        await finish(review);
        await run('alpha', [
          {
            'action': 'send',
            'peer': 'subagent:beta',
            'key': 'mail',
            'text': 'Read me.',
          },
        ]);
        final reader = TeamModel([action('inbox')], hold: true);
        final recipient = await start('beta', reader);
        await reader.reported.future;
        await runtime.cancel(owner, recipient.id);
        await finish(recipient);
        final root = scope();
        final expected = await runtime.teamWork(root, action('accepted'));
        expect(expected['accepted'], hasLength(1));
        const runId = 'budget';
        final key = (collection: 'tasks', id: 'team-test');
        File? file;
        if (hosted) {
          runtime.tasks.recordBudget(runId, {
            'type': 'budgetReserved',
            'reservationId': 'entry',
            'tokens': 17,
          });
          await runtime.tasks.flush();
          final before = store.data[key]!.rows.length;
          expect(
            () => runtime.tasks.recordBudget(runId, {
              'type': 'budgetReserved',
              'reservationId': 'invalid',
              'tokens': 99,
              'teamEvent': {'session': owner, 'ack': 'forged'},
            }),
            throwsFormatException,
          );
          await runtime.tasks.flush();
          expect(store.data[key]!.rows.length, before);
        } else {
          file = File('${runtime.tasks.directory.path}/team.jsonl');
        }
        final beforeBudgets = jsonEncode(runtime.tasks.budgets);
        await runtime.close();
        final saved = hosted
            ? store.data[key]!.rows
            : file!
                  .readAsLinesSync()
                  .map((line) => jsonDecode(line) as Json)
                  .toList();
        Future<Orchestrator> reopen() async =>
            hosted ? openHosted() : openFile();
        runtime = await reopen();
        configure(root);
        expect(await runtime.teamWork(root, action('accepted')), expected);
        expect(jsonEncode(runtime.tasks.budgets), beforeBudgets);
        await runtime.close();

        final approval = saved.lastWhere(
          (row) => row['teamEvent']?['item']?['state'] == 'approved',
        );
        final approver = approval['teamEvent']['item']['reviewTaskId'];
        final item = approval['teamEvent']['item'] as Json;
        Json replaceApproval(Json fields, {String? session}) => {
          'teamEvent': {
            'session': session ?? owner,
            'item': {...item, ...fields},
          },
        };
        void install(List<Json> rows) {
          if (hosted) {
            store.data[key] = JournalData(rows);
          } else {
            file!.writeAsStringSync(rows.map(jsonEncode).join('\n') + '\n');
          }
        }

        final tampered = [
          replaceApproval({'version': 0}),
          replaceApproval({'holder': approver}),
          replaceApproval({'reviewTaskId': item['holder']}),
          replaceApproval({}, session: newId()),
          replaceApproval({'output': 'Changed after submission'}),
          if (hosted)
            {...approval, 'budgetRun': runId, 'type': 'budgetReserved'},
          if (hosted) {...approval, 'childTask': approver},
          {...approval, 'task': {}},
        ];
        for (final row in tampered) {
          install([
            for (final old in saved) identical(old, approval) ? row : old,
          ]);
          await expectLater(reopen(), throwsFormatException);
        }
        install(
          saved
              .where(
                (row) => row['teamEvent'] == null || identical(row, approval),
              )
              .toList(),
        );
        await expectLater(reopen(), throwsFormatException);
        // Both stores must check the state at each event's position, not
        // use the actor's latest receipt or the wall clock.
        final submission = saved.singleWhere(
          (row) => row['teamEvent']?['item']?['state'] == 'submitted',
        );
        final lease = saved.singleWhere(
          (row) => row['teamEvent']?['deliveries'] != null,
        );
        for (final (event, actorId) in [
          (submission, submitter.id),
          (approval, review.id),
          (lease, recipient.id),
        ]) {
          for (final afterEnd in [false, true]) {
            final moved = <Json>[];
            for (final row in saved) {
              if (identical(row, event)) continue;
              moved.add(row);
              if (row['task']?['taskId'] == actorId &&
                  (afterEnd
                      ? row['state'] == 'cancelled'
                      : row['state'] == 'running' &&
                            row['task']['teamStopped'] == true)) {
                moved.add(event);
              }
            }
            expect(moved.length, saved.length);
            install(moved);
            await expectLater(reopen(), throwsFormatException);
          }
        }
        if (!hosted) {
          // Pre-ordering file stores wrote task receipts in separate files;
          // even a structurally valid action cannot be ordered against them.
          final perTask = <String, List<Json>>{};
          for (final row in saved) {
            if (row['task'] case final Json task) {
              perTask.putIfAbsent(task['taskId'] as String, () => []).add(row);
            }
          }
          for (final task in perTask.entries) {
            final journal = File(
              '${file!.parent.path}/${task.key}/events.jsonl',
            );
            journal.parent.createSync();
            journal.writeAsStringSync(
              task.value.map(jsonEncode).join('\n') + '\n',
            );
          }
          install(saved.where((row) => row.containsKey('teamEvent')).toList());
          await expectLater(reopen(), throwsFormatException);
          for (final id in perTask.keys) {
            Directory('${file!.parent.path}/$id').deleteSync(recursive: true);
          }
        }
        for (final changeAtAdmission in [true, false]) {
          // A plan actor can discover, but no version of its receipt can
          // authorize a write. Changing even one later row is also invalid.
          install([
            for (final row in saved)
              if (row['task']?['taskId'] == submitter.id &&
                  (changeAtAdmission || row['state'] == 'running'))
                {
                  ...row,
                  'task': {...row['task'] as Json, 'permissionMode': 'plan'},
                }
              else
                row,
          ]);
          await expectLater(reopen(), throwsFormatException);
        }
        // Older writers first persisted the effective mode at dispatch.
        install([
          for (final row in saved)
            if (row['task']?['teamMember'] == true && row['state'] == 'queued')
              {
                ...row,
                'task': {...row['task'] as Json}..remove('permissionMode'),
              }
            else
              row,
        ]);
        runtime = await reopen();
        configure(root);
        expect(await runtime.teamWork(root, action('accepted')), expected);
        await runtime.close();
        install(saved);
        runtime = await reopen();
        final readOnly = await start(
          'alpha',
          TeamModel([action('discover')]),
          mode: 'plan',
        );
        await finish(readOnly);
        expect(runtime.statusFor(owner, readOnly.id)['state'], 'succeeded');
        await runtime.close();
        runtime = await reopen();
        expect(runtime.statusFor(owner, readOnly.id)['permissionMode'], 'plan');
      },
    );
  }

  Matcher journalFailure(_TeamWriteFault fault) => isA<HostFailure>()
      .having((e) => e.source, 'source', 'teamJournal')
      .having((e) => e.cause, 'cause', same(fault.error));

  for (final fullWrite in [false, true]) {
    test(
      'ambiguous submission is fenced until file replay (fullWrite=$fullWrite)',
      () async {
        await runtime.close();
        runtime = openFile();
        await publish('fact');
        final file = File('${runtime.tasks.directory.path}/team.jsonl');
        final fault = _TeamWriteFault(
          file.path,
          (row) => row['teamEvent']?['item']?['state'] == 'submitted',
          fullWrite: fullWrite,
        );
        final member = await IOOverrides.runWithIOOverrides(
          () => start(
            'alpha',
            TeamModel([
              action('claim', id: 'fact'),
              action('submit', id: 'fact', version: 1, text: 'Delivered'),
            ]),
          ),
          fault,
        );
        await fault.hit.future.timeout(const Duration(seconds: 5));
        await expectLater(finish(member), throwsA(journalFailure(fault)));
        await expectLater(publish('blocked'), throwsA(journalFailure(fault)));
        await expectLater(runtime.close(), throwsA(journalFailure(fault)));
        expect(fault.laterWrites, 0);
        expect(file.readAsStringSync(), fault.failedContents);

        runtime = openFile();
        configure(scope());
        final before = (await runtime.teamStatus(owner)).single;
        if (fullWrite) {
          expect(before['state'], 'submitted');
        } else {
          expect(before['state'], 'available');
          await run('beta', [
            action('claim', id: 'fact'),
            action('submit', id: 'fact', version: 2, text: 'Delivered'),
          ]);
        }
        await run('review', [
          action('inspect', id: 'fact'),
          {
            ...action('approve', id: 'fact', version: fullWrite ? 1 : 2),
            'useReceipt': true,
          },
        ]);
        final accepted = await runtime.teamWork(scope(), action('accepted'));
        expect(accepted['accepted'], [containsPair('output', 'Delivered')]);
        final rows = file.readAsLinesSync().map(
          (row) => jsonDecode(row) as Json,
        );
        final sequences = <String, int>{};
        var submissions = 0;
        for (final row in rows) {
          if (row['task'] case {'taskId': final String id}) {
            final next = (sequences[id] ?? 0) + 1;
            expect(row['sequence'], next);
            sequences[id] = next;
          }
          if (row['teamEvent']?['item']?['state'] == 'submitted') submissions++;
        }
        expect(submissions, 1);
      },
    );
  }

  for (final timeout in [false, true]) {
    test(
      'stop write failure still drains members and releases file lock (timeout=$timeout)',
      () async {
        await runtime.close();
        runtime = openFile();
        final first = TeamModel([], hold: true);
        final second = TeamModel([], hold: true);
        final file = File('${runtime.tasks.directory.path}/team.jsonl');
        final fault = _TeamWriteFault(
          file.path,
          (row) => row['task']?['teamStopped'] == true,
          fullWrite: true,
        );
        await IOOverrides.runWithIOOverrides(() async {
          await start('alpha', first, deadlineMs: timeout ? 800 : null);
          await start('beta', second);
          await Future.wait([first.reported.future, second.reported.future]);
          if (timeout)
            await fault.hit.future.timeout(const Duration(seconds: 5));
          final closing = runtime.close();
          expect(runtime.close(), same(closing));
          await expectLater(closing, throwsA(journalFailure(fault)));
          await expectLater(runtime.close(), throwsA(journalFailure(fault)));
        }, fault);
        await Future.wait([
          first.stopped.future,
          second.stopped.future,
        ]).timeout(const Duration(seconds: 5));
        expect(runtime.hasRunningTasks, isFalse);
        expect(fault.laterWrites, 0);
        expect(file.readAsStringSync(), fault.failedContents);
        runtime = openFile();
        expect(runtime.tasks.records, hasLength(2));
        expect(
          runtime.tasks.records.every((task) => task.state.terminal),
          isTrue,
        );
      },
    );
  }

  test(
    'hosted task tree markers commit and replay without charging the run',
    () async {
      const key = (collection: 'tasks', id: 'team-test');
      final run = 'a' * 32;
      const marker = {'schemaVersion': 1, 'type': 'taskTreeOpened'};
      BudgetLedger root() => BudgetLedger('root', 100, (_, _) {}, []);
      final ledger = runtime.budget(run, root()).ledger!;
      final tasks = runtime.tasks;

      ledger.emit('taskTreeOpened', {});
      store.beforeCommit = (batch) async {
        expect(batch.rows, [
          {...marker, 'budgetRun': run},
        ]);
        expect(tasks.budgets[run], isEmpty);
      };
      await tasks.flush();
      store.beforeCommit = null;
      expect(tasks.budgets[run], [
        {...marker, 'budgetRun': run},
      ]);

      expect(ledger.reserve('attempt', 20), isTrue);
      ledger.settle('attempt', 12, costMicros: 3);
      await tasks.flush();
      // The task side can survive a failed session commit and be bound again.
      ledger.emit('taskTreeOpened', {});
      expect(tasks.budgets[run], hasLength(3));
      await tasks.flush();
      final rows = store.data[key]!.rows;
      expect(tasks.budgets[run], rows);
      expect(rows.map((row) => row['type']), [
        'taskTreeOpened',
        'budgetReserved',
        'budgetSettled',
        'taskTreeOpened',
      ]);
      expect((ledger.settled, ledger.spent, ledger.reserved), (12, 3, 0));

      final malformed = <(String, Json)>[
        (run, {'type': 'taskTreeOpened'}),
        (run, {...marker, 'schemaVersion': 1.0}),
        (run, {...marker, 'schemaVersion': 2}),
        (run, {...marker, 'type': 'taskTreeOpen'}),
        (run, {...marker, 'reservationId': 'attempt'}),
        (
          run,
          {
            ...marker,
            'actual': {'tokens': 0},
          },
        ),
        (run, {...marker, 'carryForward': true}),
        (run, {...marker, 'carryForward': false}),
        (run, {...marker, 'teamEvent': {}}),
        ('short', marker),
        (run.toUpperCase(), marker),
      ];
      for (final (id, payload) in malformed) {
        expect(() => tasks.recordBudget(id, payload), throwsFormatException);
      }
      await tasks.flush();
      expect(store.data[key]!.rows, rows);
      await runtime.close();
      for (final (id, payload) in malformed) {
        store.data[key] = JournalData([
          ...rows,
          {...payload, 'budgetRun': id},
        ]);
        await expectLater(openHosted(), throwsFormatException);
      }
      store.data[key] = JournalData(rows);
      runtime = await openHosted();
      expect(runtime.tasks.budgets[run], rows);
      final replayed = runtime.budget(run, root()).ledger!;
      expect((replayed.settled, replayed.spent, replayed.reserved), (12, 3, 0));
    },
  );

  test(
    'hosted carry-forward is preserved, counted once, and shape checked',
    () async {
      const key = (collection: 'tasks', id: 'team-test');
      final legacy = {
        'budgetRun': 'b' * 32,
        'schemaVersion': 1,
        'type': 'budgetSettled',
        'carryForward': true,
        'actual': {'tokens': 31, 'costMicros': 19},
      };
      await runtime.close();
      store.data[key] = JournalData([legacy]);
      runtime = await openHosted();

      BudgetLedger root() => BudgetLedger('root', 1000, (_, _) {}, [legacy]);
      final freshId = 'a' * 32;
      final written = runtime.budget(freshId, root()).ledger!;
      final recovered = runtime
          .budget(legacy['budgetRun'] as String, root())
          .ledger!;
      for (final budget in [written, recovered]) {
        expect((budget.settled, budget.spent), (31, 19));
      }
      expect(written.reserve('new-request', 9), isTrue);
      written.settle('new-request', 7, costMicros: 3);
      await runtime.tasks.flush();
      final before = store.data[key]!.rows;
      expect(before.where((row) => row['carryForward'] == true), hasLength(2));

      final malformed = [
        {
          'type': 'budgetSettled',
          'actual': {'tokens': 1},
        },
        {
          'schemaVersion': 1,
          'type': 'budgetSettled',
          'carryForward': 'true',
          'actual': {'tokens': 1, 'costMicros': 2},
        },
        {
          'schemaVersion': 1,
          'type': 'budgetSettled',
          'carryForward': true,
          'reservationId': 'unexpected',
          'actual': {'tokens': 1, 'costMicros': 2},
        },
        {
          'schemaVersion': 1,
          'type': 'budgetSettled',
          'carryForward': true,
          'actual': {'tokens': 1, 'costMicros': '2'},
        },
        {
          'schemaVersion': 1,
          'type': 'budgetReserved',
          'carryForward': true,
          'actual': {'tokens': 1, 'costMicros': 2},
        },
      ];
      for (final row in malformed) {
        expect(
          () => runtime.tasks.recordBudget('c' * 32, row),
          throwsFormatException,
        );
      }
      expect(
        () => runtime.tasks.recordBudget(
          freshId,
          {...legacy}..remove('budgetRun'),
        ),
        throwsFormatException,
      );
      await runtime.tasks.flush();
      expect(store.data[key]!.rows, before);
      await runtime.close();
      for (final row in malformed) {
        store.data[key] = JournalData([
          ...before,
          {...row, 'budgetRun': 'c' * 32},
        ]);
        await expectLater(openHosted(), throwsFormatException);
      }
      store.data[key] = JournalData(before);
      runtime = await openHosted();
      final reopened = runtime.budget(freshId, root()).ledger!;
      expect((reopened.settled, reopened.spent), (38, 22));
      final unchanged = runtime
          .budget(legacy['budgetRun'] as String, root())
          .ledger!;
      expect((unchanged.settled, unchanged.spent), (31, 19));
      final pendingId = 'd' * 32;
      runtime.tasks.recordBudget(pendingId, {
        'type': 'budgetSettled',
        'reservationId': 'previous-request',
        'actual': {'tokens': 0, 'costMicros': 0},
      });
      expect(runtime.tasks.budgets[pendingId], isEmpty);
      expect(
        () => runtime.tasks.recordBudget(
          pendingId,
          {...legacy}..remove('budgetRun'),
        ),
        throwsFormatException,
      );
      await runtime.tasks.flush();
      expect(runtime.tasks.budgets[pendingId], hasLength(1));
    },
  );

  test(
    'closed and disabled authority is retired after the last member',
    () async {
      final enabled = scope();
      for (var i = 0; i < 10; i++) {
        final root = scope(session: newId());
        final release = runtime.setTeamAuthority(
          root.sessionId,
          root.environment,
        );
        expect(await runtime.teamWork(root, action('accepted')), {
          'accepted': [],
        });
        release();
        await expectLater(
          runtime.teamWork(root, action('accepted')),
          throwsA(
            isA<ToolFailure>().having(
              (e) => e.reason,
              'reason',
              'teamAuthorityUnavailable',
            ),
          ),
        );
      }
      await publish('retire');
      final workers = [TeamModel([], hold: true), TeamModel([], hold: true)];
      final first = await start('alpha', workers.first);
      final last = await start('beta', workers.last);
      await Future.wait(workers.map((worker) => worker.reported.future));
      final release = runtime.setTeamAuthority(
        owner,
        enabled.environment,
        currentRoles: () => enabled.environment.roles.values.where(
          (role) => !revoked.contains(role.name),
        ),
      );
      release();
      final retired = isA<ToolFailure>().having(
        (e) => e.reason,
        'reason',
        'teamAuthorityRetired',
      );
      final count = runtime.tasks.records.length;
      await expectLater(
        runtime.teamWork(enabled, {
          'action': 'publish',
          'id': 'late',
          'text': 'Late publication.',
          'reviewer': 'subagent:review',
          'workers': ['subagent:beta'],
        }),
        throwsA(retired),
      );
      await expectLater(
        start('beta', TeamModel([]), install: false),
        throwsA(retired),
      );
      expect(runtime.tasks.records.length, count);
      final replacement = runtime.setTeamAuthority(
        owner,
        enabled.environment,
        currentRoles: () => enabled.environment.roles.values.where(
          (role) => !revoked.contains(role.name),
        ),
      );
      release();
      final newTask = await start('beta', TeamModel([]), install: false);
      await finish(newTask);
      expect(runtime.statusFor(owner, newTask.id)['state'], 'succeeded');
      replacement();
      revoked.add('alpha');
      runtime.reconcileTeamAuthority(owner);
      await finish(first);
      expect(runtime.statusFor(owner, first.id)['state'], 'cancelled');
      expect(runtime.statusFor(owner, last.id)['state'], 'running');
      await runtime.cancel(owner, last.id);
      await finish(last);
      await expectLater(
        runtime.teamWork(enabled, action('accepted')),
        throwsA(
          isA<ToolFailure>().having(
            (e) => e.reason,
            'reason',
            'teamAuthorityUnavailable',
          ),
        ),
      );
      configure(enabled);
      runtime.setTeamAuthority(
        owner,
        TaskEnvironment(
          model: () => throw StateError('Unused'),
          permissionMode: 'default',
          tools: const {},
        ),
      );
      await expectLater(
        runtime.teamWork(enabled, action('accepted')),
        throwsA(
          isA<ToolFailure>().having(
            (e) => e.reason,
            'reason',
            'teamAuthorityUnavailable',
          ),
        ),
      );
    },
  );
}

class TeamModel implements ModelClient {
  TeamModel(
    this.calls, {
    this.hold = false,
    this.beforeCall,
    this.failAfterCalls = false,
  });
  final bool failAfterCalls;
  final FutureOr<void> Function()? beforeCall;
  final List<Json> calls;
  final bool hold;
  final reported = Completer<void>();
  final stopped = Completer<void>();
  final results = <Json>[];
  Set<String> exposed = {};
  int _step = 0;
  String? prompt;

  @override
  String get adapter => 'fixture';

  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> tools,
    Cancellation cancellation,
  ) async* {
    exposed = tools.keys.toSet();
    prompt ??= history.last['text'] as String?;
    if (_step > 0) {
      final result = history.last['result'];
      results.add(result is Json ? result : {'result': result});
    }
    if (_step < calls.length) {
      await beforeCall?.call();
      final call = {...calls[_step++]};
      final tool = call.remove('tool') as String? ?? 'team_work';
      if (call.remove('useReceipt') == true) {
        call['receipt'] = results.lastWhere(
          (row) => row.containsKey('receipt'),
        )['receipt'];
      }
      yield CallFragment(0, jsonEncode(call), name: tool, id: newId());
      yield AttemptCompleted('toolUse', 'tool_calls');
      return;
    }
    reported.complete();
    if (failAfterCalls) throw StateError('Fixture worker failed');
    if (hold) {
      try {
        await cancellation.signal;
      } finally {
        stopped.complete();
      }
    }
    yield TextDelta('Finished');
    yield AttemptCompleted('endTurn', 'stop');
  }
}

class _DiscoveryBudget implements PolicyGate {
  bool armed = false;
  int exhaustedReads = 0;

  BudgetCeiling remaining() {
    if (!armed) return (tokens: null, costMicros: null);
    armed = false;
    exhaustedReads++;
    return (tokens: 0, costMicros: null);
  }

  @override
  Future<void> beforeExecution(Json call) async {
    if (call['name'] == 'team_work' &&
        call['arguments']['action'] == 'discover') {
      armed = true;
    }
  }

  @override
  Json decision(String name, Tool tool, Json args) => {'verdict': 'allow'};
  @override
  String get role => 'fixture';
  @override
  List<String> offers(Json decision) => const [];
  @override
  Json persist(String answer, String name, Json decision, Json call) => {};
  @override
  Json snapshot() => {};
}

final class _TeamWriteFault extends IOOverrides {
  _TeamWriteFault(this.path, this.matches, {required this.fullWrite});

  final String path;
  final bool Function(Json) matches;
  final bool fullWrite;
  final error = FileSystemException('Injected team journal write failure');
  final hit = Completer<void>();
  late String failedContents;
  int laterWrites = 0;

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return path == this.path ? _FaultingTeamFile(file, this) : file;
  }
}

final class _FaultingTeamFile implements File {
  _FaultingTeamFile(this.delegate, this.fault);
  final File delegate;
  final _TeamWriteFault fault;

  @override
  String get path => delegate.path;

  @override
  bool existsSync() => delegate.existsSync();

  @override
  void createSync({bool recursive = false, bool exclusive = false}) =>
      delegate.createSync(recursive: recursive, exclusive: exclusive);

  @override
  String readAsStringSync({Encoding encoding = utf8}) =>
      delegate.readAsStringSync(encoding: encoding);

  @override
  void writeAsStringSync(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) {
    if (fault.hit.isCompleted) {
      fault.laterWrites++;
    } else if (fault.matches(jsonDecode(contents) as Json)) {
      final written = fault.fullWrite
          ? contents
          : contents.substring(0, contents.length ~/ 2);
      delegate.writeAsStringSync(
        written,
        mode: mode,
        encoding: encoding,
        flush: true,
      );
      fault.failedContents = delegate.readAsStringSync();
      fault.hit.complete();
      throw fault.error;
    }
    delegate.writeAsStringSync(
      contents,
      mode: mode,
      encoding: encoding,
      flush: flush,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
