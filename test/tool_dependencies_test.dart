import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/harness.dart';
import 'package:flutter_agent_harness/runtime.dart' show EffectOutcomeUnknown;
import 'package:test/test.dart';

import '../example/portable.dart' show ExampleStore;

class _Client implements ModelClient {
  _Client(this.batches);
  final List<List<String>> batches;
  final views = <List<Json>>[];
  String script = 'check.dart', commandName = 'run_command';
  bool repeatProviderId = false;

  @override
  String get adapter => 'fixture';

  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> tools,
    Cancellation cancel,
  ) async* {
    views.add(List.of(history));
    if (batches.isEmpty) {
      yield TextDelta('Done');
      yield AttemptCompleted('endTurn', 'stop');
      return;
    }
    for (final (index, path) in batches.removeAt(0).indexed) {
      final command = path == 'b';
      yield CallFragment(
        index,
        jsonEncode(
          command
              ? {
                  'executable': 'dart',
                  'args': [script],
                }
              : {'path': path, 'content': 'fixture-$path'},
        ),
        name: command ? commandName : 'write_file',
        id: repeatProviderId ? 'wire' : 'wire-$path',
      );
    }
    yield AttemptCompleted('toolUse', 'tool_use');
  }
}

void main() {
  late Directory work, directory;
  late SessionStore store;
  late _Client client;
  late List<String> asked;
  late List<ToolCallBatch> batches;
  late int executions;
  late DateTime now;
  late BindToolDependencies? bind;
  late Map<String, Tool> tools;
  File file(String path) => File('${work.path}/$path');
  DurableSession open({HarnessEngine? engine}) => DurableSession(
    directory,
    store: store,
    engine: engine,
    redactJournal: (text) => text.replaceAll('private-fixture', '[redacted]'),
  );
  List<Json> rows(String type) =>
      open().transcript.events.where((row) => row['type'] == type).toList();
  List<String> ids() => [
    for (final batch in batches)
      for (final call in batch.calls) call.toolCallId,
  ];

  setUp(() {
    final root = Directory.systemTemp.createTempSync();
    addTearDown(() => root.deleteSync(recursive: true));
    work = Directory('${root.path}/work')..createSync();
    store = SessionStore(Directory('${root.path}/store'));
    directory = store.create(work);
    client = _Client([
      ['a', 'b', 'c'],
    ]);
    asked = [];
    batches = [];
    executions = 0;
    now = DateTime.utc(2040);
    // Never spawn a subprocess. The real gate still resolves and approves it.
    tools = {
      'run_command': Tool((_) {
        executions++;
        return {'status': 'ok', 'exitCode': 0};
      }, meta: const ToolMeta('run_command', '1.0.0', SideEffect.exec)),
    };
    bind = (batch) => {
      batch.calls[1].toolCallId: [batch.calls.first.toolCallId],
    };
  });

  Future<TurnOutcome> submit({
    DurableSession? session,
    String? stop,
    bool resume = false,
    bool allow = false,
    String mode = 'default',
    bool feedback = false,
    SessionHooks? hooks,
    void Function(Json)? observe,
    DateTime? deadline,
    HarnessEngine? engine,
  }) {
    String decide(Json proposal) {
      final path = proposal['arguments']['path'] as String? ?? 'b';
      asked.add(path);
      return path == 'a' && !allow ? 'deny' : 'once';
    }

    return (session ?? open(engine: engine)).submit(
      newId(),
      resume ? '' : 'Create files',
      null,
      (_) async => fail('Unexpected fallback'),
      client: client,
      resume: resume,
      tools: tools,
      hooks: hooks,
      clock: () => now,
      deadline: deadline,
      bindToolDependencies: bind == null
          ? null
          : (batch) {
              batches.add(batch);
              return bind!(batch);
            },
      policy: PolicyOptions(
        permissionMode: mode,
        decide: (proposal) async => decide(proposal),
        decideWithReason: feedback
            ? (proposal) async =>
                  ApprovalDecision(decide(proposal), reason: 'Revise the input')
            : null,
      ),
      onEvent: (event) {
        observe?.call(event);
        if (event['type'] == stop) throw HostFailure('test', 'interrupted');
      },
    );
  }

  void checkResults(List<String> statuses, {bool reconciled = false}) {
    final expected = ids();
    final receipts = [
      ...rows('toolFinished'),
      if (reconciled) ...rows('toolReconciled'),
    ];
    expect(receipts.map((e) => e['toolCallId']), unorderedEquals(expected));
    for (final history in [
      client.views.last,
      open().transcript.modelHistory(),
    ]) {
      final results = history.where((m) => m['role'] == 'tool');
      expect(results.map((m) => m['toolCallId']), expected);
      expect(results.map((m) => m['result']['status']), statuses);
      expect(
        history
            .where((m) => m['role'] == 'assistant' && m['calls'] != null)
            .expand((m) => (m['calls'] as List).cast<Json>())
            .map((m) => m['toolCallId']),
        expected,
      );
    }
  }

  void checkSkip(String reason, {int index = 1, int? source = 0}) {
    final id = ids()[index];
    final result = {
      'status': 'skipped',
      'reason': reason,
      'toolCallId': id,
      if (source != null) 'dependencyToolCallId': ids()[source],
    };
    for (final type in [
      'toolProposed',
      'approvalRequested',
      'approvalDecided',
      'toolStarted',
    ]) {
      expect(rows(type).where((e) => e['toolCallId'] == id), isEmpty);
    }
    final receipt = rows(
      'toolFinished',
    ).singleWhere((e) => e['toolCallId'] == id);
    expect(receipt['name'], index == 1 ? 'run_command' : 'write_file');
    expect(receipt['result'], result);
    for (final key in ['arguments', 'command', 'providerId', 'feedback']) {
      expect(receipt.containsKey(key), isFalse);
    }
    for (final history in [
      client.views.last,
      open().transcript.modelHistory(),
    ]) {
      final message = history.singleWhere(
        (m) => m['role'] == 'tool' && m['toolCallId'] == id,
      );
      expect(message['result'], result);
      expect(message.containsKey('arguments'), isFalse);
    }
  }

  for (final stop in [
    'modelResponded',
    'toolProposed',
    'approvalRequested',
    'approvalDecided',
    'toolFinished',
  ]) {
    test('reopen after $stop keeps C and applies denial once', () async {
      await expectLater(submit(stop: stop), throwsA(isA<HostFailure>()));
      expect(open().transcript.events.last['type'], stop);
      expect(await open().recover(), isTrue);
      expect(await open().recover(), isFalse);
      final next = open().transcript.pause!['checkpoint']['next'];
      expect(
        next['toolCallIds'],
        ids().skip(['approvalDecided', 'toolFinished'].contains(stop) ? 1 : 0),
      );
      expect((await submit(resume: true)).status, 'completed');
      expect(batches, hasLength(1));
      expect(asked, ['a', 'c']);
      expect(executions, 0);
      expect(file('a').existsSync(), isFalse);
      expect(file('c').readAsStringSync(), 'fixture-c');
      checkResults(['denied', 'skipped', 'ok']);
      checkSkip('dependencyDenied');
    });
  }

  for (final stop in [null, 'approvalDecided', 'toolFinished']) {
    test(
      'approved write unlocks a separately approved command, stop=$stop',
      () async {
        if (stop != null) {
          await expectLater(
            submit(stop: stop, allow: true),
            throwsA(isA<HostFailure>()),
          );
        }
        expect(
          (await submit(resume: stop != null, allow: true)).status,
          'completed',
        );
        expect(asked, ['a', if (stop == 'approvalDecided') 'a', 'b', 'c']);
        expect(file('a').readAsStringSync(), 'fixture-a');
        expect(executions, 1);
        expect(rows('toolStarted').map((e) => e['toolCallId']), ids());
        checkResults(['ok', 'ok', 'ok']);
      },
    );
  }

  for (final (status, reason) in [
    ('failed', 'dependencyFailed'),
    ('pending', 'dependencyPending'),
    ('running', 'dependencyPending'),
    ('ok', 'dependencyFailed'),
  ]) {
    test('status=$status with a nonzero exit cannot unlock B', () async {
      tools['write_file'] = Tool(
        (args) => args['path'] == 'a'
            ? {'status': status, 'exitCode': 1}
            : Workspace(
                work,
              ).tools(writable: true)['write_file']!.execute(args),
        meta: const ToolMeta('write_file', '1.0.0', SideEffect.write),
      );
      await submit(allow: true);
      expect(asked, ['a', 'c']);
      expect(file('c').existsSync(), isTrue);
      checkResults([status, 'skipped', 'ok']);
      checkSkip(reason);
    });
  }

  for (final ref in ['self', 'forward', 'provider', 'missing']) {
    test('$ref reference blocks only its target without echoing it', () async {
      bind = (batch) => {
        batch.calls[1].toolCallId: [
          switch (ref) {
            'self' => batch.calls[1].toolCallId,
            'forward' => batch.calls.last.toolCallId,
            'provider' => 'wire-a',
            _ => 'unverified-fixture',
          },
        ],
      };
      await submit(allow: true);
      expect(asked, ['a', 'c']);
      checkResults(['ok', 'skipped', 'ok']);
      checkSkip('invalidDependency', source: null);
      expect(
        jsonEncode(open().transcript.events),
        isNot(contains('unverified-fixture')),
      );
    });
  }

  test(
    'multiple prerequisites propagate the original denial across a reopen',
    () async {
      client = _Client([
        ['a', 'b', 'c', 'd'],
      ]);
      bind = (batch) {
        final [a, b, c, d] = batch.calls
            .map((call) => call.toolCallId)
            .toList();
        return {
          b: [a],
          d: [c, b],
        };
      };
      await expectLater(
        submit(
          feedback: true,
          observe: (event) {
            if (event['result']?['status'] == 'skipped')
              throw HostFailure('test', 'stop');
          },
        ),
        throwsA(isA<HostFailure>()),
      );
      await submit(resume: true);
      expect(asked, ['a', 'c']);
      expect(
        rows('toolFinished').first['result']['feedback'],
        'Revise the input',
      );
      checkResults(['denied', 'skipped', 'ok', 'skipped']);
      checkSkip('dependencyDenied');
      checkSkip('dependencyDenied', index: 3);
    },
  );

  test(
    'second batch binds an earlier call after a deadline and reopen',
    () async {
      client = _Client([
        ['a'],
        ['b', 'c'],
      ]);
      bind = (batch) => batch.previous.isEmpty
          ? {}
          : {
              batch.calls.first.toolCallId: [batch.previous.single.toolCallId],
            };
      final deadline = now.add(const Duration(minutes: 1));
      final turn = await submit(
        deadline: deadline,
        observe: (e) {
          if (e['type'] == 'toolFinished') now = deadline;
        },
      );
      expect(turn.status, 'paused');
      expect(
        (await submit(
          resume: true,
          deadline: now.add(const Duration(minutes: 1)),
        )).status,
        'completed',
      );
      expect(batches, hasLength(2));
      expect(batches.last.previous.single.toolCallId, ids().first);
      expect(asked, ['a', 'c']);
      checkResults(['denied', 'skipped', 'ok']);
      checkSkip('dependencyDenied');
    },
  );

  test('a previous run cannot supply a successful prerequisite', () async {
    client = _Client([
      ['x'],
    ]);
    bind = (_) => {};
    await submit(allow: true);
    final old = ids().single;
    client = _Client([
      ['b', 'c'],
    ]);
    bind = (batch) {
      expect(batch.previous, isEmpty);
      return {
        batch.calls.first.toolCallId: [old],
      };
    };
    await submit(allow: true);
    expect(asked, ['x', 'c']);
    checkSkip('invalidDependency', source: null);
  });

  for (final boundary in ['a', 'b']) {
    test(
      'started call $boundary needs reconciliation and cannot replay',
      () async {
        await expectLater(
          submit(
            allow: true,
            observe: (event) {
              if (event['type'] == 'toolStarted' &&
                  (event['arguments']['path'] ?? 'b') == boundary) {
                throw HostFailure('test', 'stop');
              }
            },
          ),
          throwsA(isA<HostFailure>()),
        );
        final unresolved = open().transcript.unresolved.single;
        expect(await open().recover(), isFalse);
        await expectLater(submit(resume: true), throwsA(isA<UnknownEffect>()));
        expect(asked, boundary == 'a' ? ['a'] : ['a', 'b']);
        await open().reconcile(unresolved['toolCallId'], newId());
        await submit(resume: true, allow: true);
        expect(executions, 0);
        expect(
          rows(
            'toolStarted',
          ).where((e) => e['toolCallId'] == unresolved['toolCallId']),
          hasLength(1),
        );
        expect(asked, boundary == 'a' ? ['a', 'c'] : ['a', 'b', 'c']);
        checkResults(
          boundary == 'a'
              ? ['unknown', 'skipped', 'ok']
              : ['ok', 'unknown', 'ok'],
          reconciled: true,
        );
        if (boundary == 'a') checkSkip('dependencyUnknown');
      },
    );
  }

  test(
    'unknown effect pauses the suffix until explicit reconciliation',
    () async {
      tools['write_file'] = Tool((args) {
        if (args['path'] == 'a')
          throw const EffectOutcomeUnknown('testUnknown');
        return Workspace(
          work,
        ).tools(writable: true)['write_file']!.execute(args);
      }, meta: const ToolMeta('write_file', '1.0.0', SideEffect.write));
      expect((await submit(allow: true)).status, 'paused');
      await expectLater(submit(resume: true), throwsA(isA<UnknownEffect>()));
      await open().reconcile(ids().first, newId());
      await submit(resume: true);
      expect(asked, ['a', 'c']);
      checkResults(['unknown', 'skipped', 'ok']);
      checkSkip('dependencyUnknown');
    },
  );

  test(
    'expired approval is not a denial, even if the policy later allows edits',
    () async {
      final engine = HarnessEngine(
        approvals: ApprovalCoordinator(clock: () => now),
        externalApprovals: true,
        approvalTtl: Duration.zero,
      );
      expect((await submit(engine: engine)).status, 'paused');
      expect(rows('approvalDecided'), isEmpty);
      expect(rows('toolFinished'), isEmpty);
      await submit(resume: true, mode: 'acceptEdits');
      expect(asked, ['a']);
      checkResults(['denied', 'skipped', 'ok']);
      checkSkip('dependencyDenied');
    },
  );

  test(
    'a recovered effective proposal cannot be retargeted by another hook',
    () async {
      SessionHooks replace(String target) => SessionHooks(
        beforeToolCall: (event, _) => event['arguments']['path'] == 'c'
            ? const HookDecision.allow()
            : HookDecision.modify({'path': target, 'content': 'safe'}),
      );
      await expectLater(
        submit(stop: 'approvalRequested', hooks: replace('reviewed')),
        throwsA(isA<HostFailure>()),
      );
      await submit(resume: true, allow: true, hooks: replace('different'));
      expect(asked, ['c']);
      expect(rows('toolFinished').first['result']['reason'], 'stale');
      for (final path in ['a', 'reviewed', 'different']) {
        expect(file(path).existsSync(), isFalse);
      }
      checkSkip('dependencyDenied');
    },
  );

  test(
    'tightened permissions deny the remaining writes after a reopen',
    () async {
      await expectLater(
        submit(stop: 'approvalRequested'),
        throwsA(isA<HostFailure>()),
      );
      await submit(resume: true, allow: true, mode: 'plan');
      expect(asked, isEmpty);
      expect(rows('toolStarted'), isEmpty);
      checkResults(['denied', 'skipped', 'denied']);
    },
  );

  test('protected arguments are unavailable after recovery', () async {
    client.script = 'private-fixture';
    await expectLater(
      submit(stop: 'approvalRequested'),
      throwsA(isA<HostFailure>()),
    );
    expect(batches.single.calls[1].argumentsRedacted, isTrue);
    await submit(resume: true, allow: true);
    expect(asked, ['a', 'c']);
    expect(executions, 0);
    checkResults(['ok', 'rejected', 'ok']);
    expect(
      jsonEncode([open().transcript.events, client.views]),
      isNot(contains('private-fixture')),
    );
  });

  for (final enabled in [false, true]) {
    for (final feedback in [false, true]) {
      test(
        'empty binding=$enabled keeps legacy feedback=$feedback behavior',
        () async {
          bind = enabled ? (_) => {} : null;
          await submit(feedback: feedback);
          expect(asked, feedback ? ['a'] : ['a', 'b', 'c']);
          expect(executions, feedback ? 0 : 1);
          if (feedback) {
            expect(
              rows('toolFinished').first['result']['feedback'],
              'Revise the input',
            );
            expect(
              rows('toolFinished').last['result']['reason'],
              'approvalDenied',
            );
          }
        },
      );
    }
  }

  test('legacy crash journals have only their outstanding approval', () async {
    bind = null;
    await expectLater(
      submit(stop: 'approvalRequested'),
      throwsA(isA<HostFailure>()),
    );
    expect(await open().recover(), isTrue);
    expect(
      open().transcript.pause!['checkpoint']['next']['calls'],
      hasLength(1),
    );
    bind = (_) => fail('Unexpected binding');
    await submit(resume: true);
    expect(asked, ['a']);
    expect(rows('toolFinished'), hasLength(1));
  });
  test(
    'a normal deadline preserves all calls without a second binding',
    () async {
      final deadline = now.add(const Duration(minutes: 1));
      final turn = await submit(
        deadline: deadline,
        observe: (event) {
          if (event['type'] == 'approvalRequested') now = deadline;
        },
      );
      expect(turn.status, 'paused');
      expect(rows('approvalDecided'), isEmpty);
      expect(rows('toolFinished'), isEmpty);
      expect(
        open().transcript.pause!['checkpoint']['next']['toolCallIds'],
        ids(),
      );
      bind = null;
      await submit(resume: true, deadline: now.add(const Duration(minutes: 1)));
      expect(asked, ['a', 'a', 'c']);
      checkResults(['denied', 'skipped', 'ok']);
      checkSkip('dependencyDenied');
    },
  );

  test('the approval checkpoint keeps the exact reviewed arguments', () async {
    await expectLater(
      submit(
        stop: 'approvalRequested',
        hooks: SessionHooks(
          beforeToolCall: (_, _) => const HookDecision.modify({
            'path': 'reviewed',
            'content': 'safe',
          }),
        ),
      ),
      throwsA(isA<HostFailure>()),
    );
    await open().recover();
    final checkpoint = open().transcript.pause!['checkpoint']['next'];
    expect(checkpoint['calls'].first['arguments']['path'], 'reviewed');
    await submit(resume: true, allow: true);
    expect(asked, ['reviewed', 'b', 'c']);
    expect(file('a').existsSync(), isFalse);
    expect(file('reviewed').readAsStringSync(), 'safe');
    checkResults(['ok', 'ok', 'ok']);
  });

  test('a suspension after starting an effect cannot replay it', () async {
    tools['run_command'] = Tool((_) {
      executions++;
      throw const ToolSuspension('wait', {});
    }, meta: const ToolMeta('run_command', '1.0.0', SideEffect.exec));
    expect((await submit(allow: true)).status, 'paused');
    await expectLater(submit(resume: true), throwsA(isA<UnknownEffect>()));
    await open().reconcile(ids()[1], newId());
    await submit(resume: true);
    expect(executions, 1);
    expect(asked, ['a', 'b', 'c']);
    checkResults(['ok', 'unknown', 'ok'], reconciled: true);
  });

  test(
    'a skipped command never copies protected data to the model or UI',
    () async {
      client.script = 'private-fixture';
      final events = <Json>[];
      await submit(observe: events.add, feedback: true);
      expect(
        jsonEncode([events, client.views, open().transcript.events]),
        isNot(contains('private-fixture')),
      );
      expect(asked, ['a', 'c']);
      checkResults(['denied', 'skipped', 'ok']);
      checkSkip('dependencyDenied');
    },
  );

  test(
    'a failed approval commit leaves the complete prior batch durable',
    () async {
      final db = ExampleStore();
      final sessions = Sessions(db);
      final repo = sessions.session(
        await sessions.create(workspace: work.resolveSymbolicLinksSync()),
      );
      DurableSession stored() =>
          DurableSession.stored(repo, suppliedWorkspace: work);
      Future<TurnOutcome> run(bool resume) => stored().submit(
        newId(),
        resume ? '' : 'Write',
        null,
        (_) async => fail('Unexpected fallback'),
        client: client,
        resume: resume,
        policy: PolicyOptions(
          decide: (call) async {
            final path = call['arguments']['path'];
            asked.add(path);
            return path == 'c' ? 'once' : 'deny';
          },
        ),
        bindToolDependencies: (batch) {
          batches.add(batch);
          return bind!(batch);
        },
      );
      db.beforeCommit = (batch) async {
        if (batch.rows.any((row) => row['type'] == 'approvalRequested'))
          throw StateError('fixture');
      };
      await expectLater(run(false), throwsStateError);
      expect(asked, isEmpty);
      final response = (await stored().read()).events.last;
      expect(response['type'], 'modelResponded');
      expect(response['successDependencies'], {
        ids()[1]: [ids().first],
      });
      expect((response['calls'] as List).map((c) => c['toolCallId']), ids());
      db.beforeCommit = null;
      expect((await run(true)).status, 'completed');
      expect(batches, hasLength(1));
      expect(asked, ['a', 'c']);
      expect(file('c').existsSync(), isTrue);
      expect(
        client.views.last
            .where((m) => m['role'] == 'tool')
            .map((m) => m['result']['status']),
        ['denied', 'skipped', 'ok'],
      );
    },
  );

  test(
    'an empty declaration still revises the batch after a decision crash',
    () async {
      bind = (_) => {};
      await expectLater(
        submit(stop: 'approvalDecided', feedback: true),
        throwsA(isA<HostFailure>()),
      );
      await submit(resume: true);
      expect(asked, ['a']);
      checkResults(['denied', 'skipped', 'skipped']);
      expect(
        rows('toolFinished').first['result']['feedback'],
        'Revise the input',
      );
    },
  );

  for (final stored in [false, true]) {
    for (final empty in [false, true]) {
      for (final interrupt in [false, true]) {
        test('revision stays in its response: stored=$stored, '
            'empty binder on resume=$empty, interrupted=$interrupt', () async {
          client = _Client([
            ['a', 'b'],
            ['c'],
          ]);
          final sessions = Sessions(ExampleStore());
          final repo = stored
              ? sessions.session(
                  await sessions.create(
                    workspace: work.resolveSymbolicLinksSync(),
                  ),
                )
              : null;
          DurableSession reopen() => repo == null
              ? open()
              : DurableSession.stored(repo, suppliedWorkspace: work);

          Future<TurnOutcome> run({bool resume = false, String? stop}) async {
            final session = reopen();
            try {
              return await submit(
                session: session,
                resume: resume,
                feedback: true,
                stop: stop,
              );
            } finally {
              await session.close();
            }
          }

          // Only a bound response has a durable suffix before b is proposed.
          bind = empty || interrupt ? (_) => {} : null;
          if (interrupt) {
            await expectLater(
              run(stop: 'toolFinished'),
              throwsA(isA<HostFailure>()),
            );
            if (!empty) bind = null;
            await expectLater(
              run(resume: true, stop: 'approvalRequested'),
              throwsA(isA<HostFailure>()),
            );
            expect(asked, ['a']);
            expect(file('c').existsSync(), isFalse);
          }
          expect((await run(resume: interrupt)).status, 'completed');
          final session = reopen();
          addTearDown(session.close);
          expect(await session.recover(), isFalse);
          final state = await session.read();
          Iterable<Json> events(String type) =>
              state.events.where((row) => row['type'] == type);
          final finished = events('toolFinished').toList();
          expect(finished.map((row) => row['result']['status']), [
            'denied',
            'skipped',
            'ok',
          ]);
          expect(finished[1]['result']['reason'], 'approvalDenied');
          final ids = finished.map((row) => row['toolCallId']).toList();
          expect(ids.toSet(), hasLength(3));
          expect(asked, ['a', 'c']);
          expect(events('approvalRequested').map((row) => row['toolCallId']), [
            ids.first,
            if (interrupt) ids.last,
            ids.last,
          ]);
          expect(events('approvalDecided').map((row) => row['approved']), [
            false,
            true,
          ]);
          expect(events('toolStarted').single['toolCallId'], ids.last);
          expect(executions, 0);
          expect(file('c').readAsStringSync(), 'fixture-c');
          for (final history in [client.views.last, state.modelHistory()]) {
            final results = history.where((row) => row['role'] == 'tool');
            expect(results.map((row) => row['toolCallId']), ids);
            expect(
              results.map((row) => row['result']),
              finished.map((row) => row['result']),
            );
          }
        });
      }
    }
  }

  test('a local ID from another session is not a prerequisite', () async {
    final first = directory;
    client = _Client([
      ['x'],
    ]);
    bind = (_) => {};
    await submit(allow: true);
    final foreign = batches.single;
    directory = store.create(work);
    expect(first.path, isNot(directory.path));
    asked.clear();
    batches.clear();
    client = _Client([
      ['a', 'b', 'c'],
    ]);
    bind = (batch) {
      expect(batch.sessionId, isNot(foreign.sessionId));
      expect(batch.previous, isEmpty);
      return {
        batch.calls[1].toolCallId: [foreign.calls.single.toolCallId],
      };
    };
    await submit(allow: true);
    expect(asked, ['a', 'c']);
    checkResults(['ok', 'skipped', 'ok']);
    checkSkip('invalidDependency', source: null);
    expect(
      jsonEncode(open().transcript.events),
      isNot(contains(foreign.calls.single.toolCallId)),
    );
  });

  test('a prerequisite cannot restore an unavailable tool on resume', () async {
    client = _Client([
      ['a', 'b', 'c'],
    ])..commandName = 'temporary_command';
    tools[client.commandName] = tools['run_command']!;
    await expectLater(
      submit(allow: true, stop: 'toolFinished'),
      throwsA(isA<HostFailure>()),
    );
    tools.remove(client.commandName);
    await submit(resume: true);
    expect(asked, ['a', 'c']);
    expect(executions, 0);
    checkResults(['ok', 'unavailable', 'ok']);
  });

  test(
    'a second response cannot reuse a repeated provider ID as an edge',
    () async {
      client = _Client([
        ['a'],
        ['b', 'c'],
      ])..repeatProviderId = true;
      bind = (batch) {
        expect(
          () => batch.calls.first.arguments['path'] = 'changed',
          throwsUnsupportedError,
        );
        return batch.previous.isEmpty
            ? {}
            : {
                batch.calls.first.toolCallId: [
                  batch.previous.single.toolCallId,
                ],
              };
      };
      await submit();
      expect(ids().toSet(), hasLength(3));
      expect(asked, ['a', 'c']);
      checkResults(['denied', 'skipped', 'ok']);
      checkSkip('dependencyDenied');
    },
  );
}
