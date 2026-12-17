import 'dart:async';
import 'dart:io';

import 'package:flutter_agent_harness/harness.dart';
import 'package:flutter_agent_harness/runtime.dart' show EffectOutcomeUnknown;
import 'package:test/test.dart';

import '../example/portable.dart' show ExampleStore, ExampleDocuments;

void main() {
  for (final streaming in [true, false]) {
    for (final revokeAt in ['first', 'last', 'never']) {
      test(
        'response authority at $revokeAt delta (streaming: $streaming)',
        () async {
          final sessions = Sessions(ExampleStore());
          const workspace = 'tenant/response';
          var authorized = true;
          final model = _ResponseFixture(streaming, (phase) {
            if (phase == revokeAt) authorized = false;
          });
          final binding =
              AgentDefinition(
                name: 'proofreader',
                model: 'local/fixture',
                instructions: 'Reply briefly.',
                createClient: (_, _, _) => model,
              ).bind(
                workspace: workspace,
                checkAuthority: () {
                  if (!authorized) throw StateError('Revoked');
                },
              );
          final id = await sessions.create(
            workspace: workspace,
            agent: binding,
          );
          final repository = sessions.session(id);
          final session = DurableSession.stored(repository, agent: binding);
          addTearDown(session.close);
          final output = <String>[];
          final result = await session.submit(
            newId(),
            'Review',
            null,
            (_) async => false,
            tokenBudget: 1000,
            outputReserve: 32,
            onDelta: (row) => output.add(row['text'] as String),
          );
          final rows = await repository.history();
          expect(rows.where((e) => e['type'] == 'budgetSettled'), hasLength(1));
          if (revokeAt == 'never') {
            expect(result.answer, 'Prefix private suffix');
            expect(result.status, 'completed');
            return;
          }
          expect(result.answer, isNull);
          expect(result.status, 'cancelled');
          expect(output.join(), isNot(contains('private suffix')));
          expect(rows.where((row) => row['type'] == 'modelResponded'), isEmpty);
          expect(rows.last['status'], 'cancelled');
        },
      );
    }
  }

  for (final nested in [false, true]) {
    test(
      'manual named summary obeys the session budget (nested: $nested)',
      () async {
        final sessions = Sessions(ExampleStore());
        const workspace = 'tenant/summary';
        AgentParentAuthority? parent;
        if (nested) {
          final release = Completer<void>();
          final parentBinding = AgentDefinition(
            name: 'coordinator',
            model: 'local/fixture',
            instructions: 'Coordinate.',
            createClient: (_, _, _) => _RecordingClient(wait: release.future),
          ).bind(workspace: workspace);
          final parentId = await sessions.create(
            workspace: workspace,
            agent: parentBinding,
          );
          final owner = DurableSession.stored(
            sessions.session(parentId),
            agent: parentBinding,
          );
          final grant = Completer<AgentParentAuthority>();
          final work = owner.submit(
            newId(),
            'Coordinate',
            null,
            (_) async => false,
            tokenBudget: 30000,
            outputReserve: 32,
            onEvent: (event) {
              if (event['type'] == 'runStarted')
                grant.complete(owner.authorizeChild());
            },
          );
          unawaited(
            work.then<void>(
              (_) {},
              onError: (Object error, StackTrace stack) {
                if (!grant.isCompleted) grant.completeError(error, stack);
              },
            ),
          );
          addTearDown(() async {
            release.complete();
            await work;
            await owner.close();
          });
          parent = await grant.future;
        }
        final binding =
            AgentDefinition(
              name: 'proofreader',
              model: 'local/fixture',
              instructions: 'Reply briefly.',
              createClient: (_, _, _) => _RecordingClient(),
            ).bind(
              workspace: workspace,
              parentAuthority: parent,
              modelFactory: (_) => _SummaryFixture(),
            );
        final id = await sessions.create(workspace: workspace, agent: binding);
        final repository = sessions.session(id);
        final session = DurableSession.stored(repository, agent: binding);
        addTearDown(session.close);
        for (final task in [
          'Review the first section ${'detail ' * 250}',
          'Review the second section',
        ]) {
          expect(
            (await session.submit(
              newId(),
              task,
              null,
              (_) async => false,
            )).status,
            'completed',
          );
        }
        final summarizer = binding.buildClient() as _SummaryFixture;
        final options = PolicyOptions(agent: binding);
        Future<Json> compact() => session.inspectContext(
          8192,
          512,
          options,
          compact: true,
          summarizer: summarizer,
        );
        Future<int> settlements() async => (await repository.history())
            .where((row) => row['type'] == 'budgetSettled')
            .length;
        final settledBefore = await settlements();
        await session.setBudget(newId(), 0, null, null);
        final denied = await compact();
        expect(denied['action'], 'tokenBudget');
        expect(denied['reason'], 'tokenBudget');
        expect(summarizer.requests, 0);
        expect(await settlements(), settledBefore);
        await session.setBudget(newId(), 30000, null, null);
        final compacted = await compact();
        expect(compacted['action'], 'compacted');
        expect(compacted['after'], lessThan(compacted['before'] as int));
        expect(compacted['reason'], isNull);
        expect(summarizer.requests, 1);
        expect(
          (await repository.history())
              .where((row) => row['type'] == 'compactionCommitted')
              .single['method'],
          'model',
        );
        expect(await settlements(), settledBefore + 1);
      },
    );
  }

  for (final parentRegistered in [false, true]) {
    test(
      'parent turn registry caps the child even if both definitions admit the tool ($parentRegistered)',
      () async {
        final sessions = Sessions(ExampleStore());
        const workspace = 'tenant/registration';
        final unblock = Completer<void>();
        var writes = 0;
        final registered = Tool(
          (_) {
            writes++;
            return {'status': 'ok'};
          },
          meta: ToolMeta(
            'publish',
            '1',
            SideEffect.write,
            resourceKind: 'capability',
          ),
          discoveryRoles: const {'coding'},
          resolveCapability: (_) => CapabilityResource('publish', '1'),
        );
        final parentBinding = AgentDefinition(
          name: 'coordinator',
          model: 'local/parent',
          instructions: 'Wait.',
          permissionMode: 'bypassPermissions',
          tools: ['publish'],
          createClient: (_, _, _) => _RecordingClient(wait: unblock.future),
        ).bind(workspace: workspace);
        final parentId = await sessions.create(
          workspace: workspace,
          agent: parentBinding,
        );
        final owner = DurableSession.stored(
          sessions.session(parentId),
          agent: parentBinding,
        );
        final authority = Completer<AgentParentAuthority>();
        final parentTurn = owner.submit(
          newId(),
          'Wait',
          null,
          (_) async => true,
          tokenBudget: 15000,
          outputReserve: 32,
          policy: PolicyOptions(
            agent: parentBinding,
            permissionMode: 'bypassPermissions',
          ),
          tools: {if (parentRegistered) 'publish': registered},
          onEvent: (event) {
            if (event['type'] == 'runStarted')
              authority.complete(owner.authorizeChild());
          },
        );
        unawaited(
          parentTurn.then<void>(
            (_) {},
            onError: (Object error, StackTrace stack) {
              if (!authority.isCompleted) authority.completeError(error, stack);
            },
          ),
        );
        addTearDown(() async {
          unblock.complete();
          await parentTurn;
          await owner.close();
        });
        final inventory = <Set<String>>[];
        final binding = AgentDefinition(
          name: 'proofreader',
          model: 'local/child',
          instructions: 'Publish.',
          permissionMode: 'bypassPermissions',
          tools: ['publish'],
          createClient: (_, _, _) =>
              _RecordingClient(callTool: true, output: inventory),
        ).bind(workspace: workspace, parentAuthority: await authority.future);
        final childId = await sessions.create(
          workspace: workspace,
          agent: binding,
        );
        final child = DurableSession.stored(
          sessions.session(childId),
          agent: binding,
        );
        addTearDown(child.close);
        await child.submit(
          newId(),
          'Publish',
          null,
          (_) async => true,
          policy: PolicyOptions(
            agent: binding,
            permissionMode: 'bypassPermissions',
          ),
          tools: {'publish': registered},
          outputReserve: 32,
        );
        expect(inventory.first.contains('publish'), parentRegistered);
        expect(writes, parentRegistered ? 1 : 0);
      },
    );
  }

  for (final expire in [false, true]) {
    test(
      'three live agent levels terminate from parent ${expire ? 'deadline' : 'cancel'}',
      () async {
        final sessions = Sessions(ExampleStore());
        const workspace = 'tenant/tree';
        final unblock = Completer<void>();
        var now = DateTime.utc(2030);
        final deadline = now.add(const Duration(minutes: 1));
        final completed = <Future<TurnOutcome>>[];
        final requests = <Set<String>>[];
        Future<(DurableSession, AgentParentAuthority)> start(
          String name,
          AgentParentAuthority? parent,
        ) async {
          final binding = AgentDefinition(
            name: name,
            model: 'local/fixture',
            instructions: 'Wait for owner.',
            createClient: (_, _, _) =>
                _RecordingClient(wait: unblock.future, output: requests),
          ).bind(workspace: workspace, parentAuthority: parent);
          final id = await sessions.create(
            workspace: workspace,
            agent: binding,
          );
          final session = DurableSession.stored(
            sessions.session(id),
            agent: binding,
          );
          addTearDown(session.close);
          final grant = Completer<AgentParentAuthority>();
          final turn = session.submit(
            newId(),
            'Wait',
            null,
            (_) async => false,
            tokenBudget: 2000,
            outputReserve: 32,
            clock: () => now,
            deadline: parent == null ? deadline : null,
            onEvent: (event) {
              if (event['type'] == 'runStarted')
                grant.complete(session.authorizeChild());
            },
          );
          unawaited(
            turn.then<void>(
              (_) {},
              onError: (Object error, StackTrace stack) {
                if (!grant.isCompleted) grant.completeError(error, stack);
              },
            ),
          );
          completed.add(turn);
          return (session, await grant.future);
        }

        final (owner, root) = await start('coordinator', null);
        final (_, child) = await start('planner', root);
        final (_, grandchild) = await start('proofreader', child);
        final sentBeforeStop = requests.length;
        if (expire) {
          now = deadline.add(const Duration(seconds: 1));
          unblock.complete();
        } else {
          expect(await owner.cancelAsync('tree-cancel'), isNotNull);
        }
        final outcomes = await Future.wait(completed);
        expect(outcomes.map((result) => result.answer), everyElement(isNull));
        expect(
          outcomes.skip(1).map((result) => result.status),
          everyElement('cancelled'),
        );
        expect(grandchild.check, throwsStateError);
        expect(requests, hasLength(sentBeforeStop));
      },
    );
  }

  for (final portable in [true, false]) {
    for (final fixture in [
      (id: 'publish', type: SideEffect.write),
      (id: 'publish', type: SideEffect.exec),
      (id: 'mcp:fixture', type: SideEffect.exec),
    ]) {
      test(
        'operator acknowledges a permanently revoked effect (portable: $portable, ${fixture.id}/${fixture.type.name})',
        () async {
          final directory = Directory.systemTemp.createTempSync();
          addTearDown(() => directory.deleteSync(recursive: true));
          final workspace = directory.resolveSymbolicLinksSync();
          final storage = ExampleStore(), sessions = Sessions(storage);
          final native = SessionStore(Directory('${directory.path}/sessions'));
          var allowed = true;
          final effect = (
            id: fixture.id,
            revision: '1',
            sideEffect: fixture.type,
          );
          final member =
              AgentDefinition(
                name: 'proofreader',
                model: 'local/fixture',
                instructions: 'Publish once.',
                permissionMode: 'bypassPermissions',
                tools: ['publish'],
                mcp: ['fixture'],
                createClient: (_, _, _) => _RecordingClient(callTool: true),
              ).bindDirectory(
                directory,
                checkAuthority: () {
                  if (!allowed) throw StateError('Revoked');
                },
              );
          final file = portable
              ? null
              : native.create(directory, agent: member);
          final id = portable
              ? await sessions.create(workspace: workspace, agent: member)
              : await FileSessionRepository(
                  file!,
                ).history().then((rows) => rows.first['sessionId'] as String);
          final repository = portable
              ? sessions.session(id)
              : FileSessionRepository(file!);
          final session = portable
              ? DurableSession.stored(repository, agent: member)
              : DurableSession(file!, store: native, agent: member);
          var writes = 0;
          final uncertain = await session.submit(
            newId(),
            'Publish once',
            null,
            (_) async => true,
            policy: PolicyOptions(
              agent: member,
              permissionMode: 'bypassPermissions',
            ),
            tools: {
              'publish': Tool(
                (_) {
                  writes++;
                  throw const EffectOutcomeUnknown('fixtureLostResponse');
                },
                meta: ToolMeta(
                  'publish',
                  '1',
                  effect.sideEffect,
                  resourceKind: 'capability',
                ),
                resolveCapability: (_) =>
                    CapabilityResource(effect.id, effect.revision),
              ),
            },
          );
          expect(uncertain.status, 'failed');
          expect(writes, 1);
          final call =
              (await session.read()).unresolved.single['toolCallId'] as String;
          await session.close();
          allowed = false;
          final next = AgentDefinition(
            name: 'editor',
            model: 'local/fixture',
            instructions: 'Continue.',
            createClient: (_, _, _) => _RecordingClient(),
          ).bindDirectory(directory);
          final sibling = portable
              ? DurableSession.stored(
                  sessions.session(
                    await sessions.create(workspace: workspace, agent: next),
                  ),
                  agent: next,
                )
              : DurableSession(
                  native.create(directory, agent: next),
                  store: native,
                  agent: next,
                );
          addTearDown(sibling.close);
          Future<TurnOutcome> continueTurn() =>
              sibling.submit(newId(), 'Continue', null, (_) async => false);
          await expectLater(
            continueTurn(),
            throwsA(
              isA<WorkspaceEffectConflict>().having(
                (error) => error.toString(),
                'message',
                allOf(isNot(contains(id)), isNot(contains(call))),
              ),
            ),
          );
          SessionEffectRecovery host(bool operator) {
            bool authorize(
              String w,
              String s,
              String c,
              String receipt,
              ExternalEffect target,
            ) =>
                operator &&
                w == workspace &&
                s == id &&
                c == call &&
                receipt == 'verified-1';
            return portable
                ? SessionEffectRecovery.stored(storage, id, authorize)
                : SessionEffectRecovery.file(file!, authorize);
          }

          Future<void> acknowledge(bool operator, {ExternalEffect? target}) =>
              host(operator).acknowledge(
                workspace: workspace,
                session: id,
                call: call,
                receipt: 'verified-1',
                effect: target ?? effect,
              );
          await expectLater(acknowledge(false), throwsStateError);
          await expectLater(
            acknowledge(
              true,
              target: (
                id: 'wrong',
                revision: effect.revision,
                sideEffect: effect.sideEffect,
              ),
            ),
            throwsStateError,
          );
          await expectLater(
            acknowledge(
              true,
              target: (
                id: effect.id,
                revision: 'wrong',
                sideEffect: effect.sideEffect,
              ),
            ),
            throwsStateError,
          );
          await expectLater(
            acknowledge(
              true,
              target: (
                id: effect.id,
                revision: effect.revision,
                sideEffect: SideEffect.read,
              ),
            ),
            throwsStateError,
          );
          await Future.wait([acknowledge(true), acknowledge(true)]);
          expect(
            (await repository.history()).where(
              (row) => row['type'] == 'toolReconciled',
            ),
            hasLength(1),
          );
          await expectLater(
            DurableSession.stored(repository, agent: member).read(),
            throwsStateError,
          );
          expect((await continueTurn()).answer, 'Reviewed.');
          expect(writes, 1);
        },
      );
    }
  }

  test(
    'operator receipts cannot reconcile non-external or running work',
    () async {
      final store = ExampleStore();
      final sessions = Sessions(store);
      const workspace = 'tenant/receipt-scope';
      final binding = AgentDefinition(
        name: 'proofreader',
        model: 'local/fixture',
        instructions: 'Review.',
      ).bind(workspace: workspace);
      final id = await sessions.create(workspace: workspace, agent: binding);
      final repo = sessions.session(id);
      final writer = await repo.open();
      final effect = (
        id: 'publish',
        revision: '1',
        sideEffect: SideEffect.write,
      );
      const capability = {
        'kind': 'capability',
        'id': 'publish',
        'revision': '1',
      };
      writer.record({
        'type': 'toolStarted',
        'runId': 'turn',
        'toolCallId': 'local',
        'name': 'write_file',
        'localFile': true,
        'sideEffect': 'write',
        'capability': capability,
      });
      writer.record({
        'type': 'jobSpawned',
        'runId': 'turn',
        'toolCallId': 'running',
        'jobId': 'active',
      });
      writer.record({
        'type': 'toolFinished',
        'runId': 'turn',
        'toolCallId': 'running',
        'name': 'publish',
        'sideEffect': 'write',
        'capability': capability,
        'result': {'status': 'running', 'jobId': 'active'},
      });
      await writer.close();
      final host = SessionEffectRecovery.stored(
        store,
        id,
        (_, _, _, _, _) => true,
      );
      for (final call in ['local', 'running', 'missing']) {
        await expectLater(
          host.acknowledge(
            workspace: workspace,
            session: id,
            call: call,
            receipt: 'verified',
            effect: effect,
          ),
          throwsStateError,
        );
      }
      expect(
        (await repo.history()).where((e) => e['type'] == 'toolReconciled'),
        isEmpty,
      );
    },
  );

  test(
    'a finished MCP call with an unknown effect still needs reconciliation',
    () {
      final call = {
        'runId': 'turn',
        'toolCallId': 'call',
        'name': 'mcp__service__write',
      };
      final start = {
        ...call,
        'type': 'toolStarted',
        'sideEffect': 'exec',
        'capability': {'id': 'mcp:service'},
      };
      final unknown = {
        ...call,
        'type': 'toolFinished',
        'result': {'status': 'unknown', 'reason': 'mcpOutcomeUnknown'},
      };
      final journal = [start, unknown];
      final pending = Transcript.fold(journal).unresolved.single;
      expect(pending['capability'], {'id': 'mcp:service'});
      expect(pending['result'], unknown['result']);
      expect(Transcript.fold([unknown]).unresolved, isEmpty);
      expect(
        Transcript.fold([
          ...journal,
          {...unknown, 'type': 'toolReconciled'},
        ]).unresolved,
        isEmpty,
      );
    },
  );

  test('a named session rejects another member and survives release', () async {
    final root = Directory.systemTemp.createTempSync('named-agent-');
    addTearDown(() => root.deleteSync(recursive: true));
    final store = SessionStore(Directory('${root.path}/sessions'));
    AgentDefinition member(String name) => AgentDefinition(
      name: name,
      model: 'local/test',
      instructions: 'Answer briefly.',
    );
    expect(() => member('reviewer'), throwsFormatException);
    expect(() => member('coder'), throwsFormatException);
    final reviewer = member('proofreader'), writer = member('copywriter');
    final binding = reviewer.bindDirectory(root);
    final dir = store.create(root, agent: binding);
    final first = DurableSession(dir, store: store, agent: binding);
    expect((await first.read()).events.first['agent'], binding.identity);
    await first.close();
    final wrong = DurableSession(
      dir,
      store: store,
      agent: writer.bindDirectory(root),
    );
    await expectLater(wrong.read(), throwsStateError);
    final alias = Link('${root.path}/alias')..createSync(root.path);
    final fromAlias = reviewer.bindDirectory(Directory(alias.path));
    expect(fromAlias.identity, binding.identity);
    final other = Directory('${root.path}/other')..createSync();
    final wrongWorkspace = DurableSession(
      dir,
      store: store,
      agent: reviewer.bindDirectory(other),
    );
    await expectLater(wrongWorkspace.read(), throwsStateError);
    final reopened = DurableSession(dir, store: store, agent: fromAlias);
    expect((await reopened.read()).events.first['agent'], binding.identity);
    await reopened.archiveAgent();
    await expectLater(reopened.read(), throwsStateError);
    await reopened.close();
  });

  test(
    'bound model receives only admitted schemas and revocation prevents a request',
    () async {
      final root = Directory.systemTemp.createTempSync('named-agent-run-');
      addTearDown(() => root.deleteSync(recursive: true));
      final store = SessionStore(Directory('${root.path}/sessions'));
      final client = _RecordingClient();
      var allowed = true;
      final definition = AgentDefinition(
        name: 'proofreader',
        model: 'local/mock',
        instructions: 'Proofread a sentence.',
        thinkingLevel: ThinkingLevel.low,
        tools: ['history_search'],
        createClient: (model, instructions, thinking) {
          expect(model, 'local/mock');
          expect(instructions, 'Proofread a sentence.');
          expect(thinking, ThinkingLevel.low);
          return client;
        },
      );
      final binding = definition.bindDirectory(
        root,
        checkAuthority: () {
          if (!allowed) throw StateError('Revoked');
        },
      );
      final dir = store.create(root, agent: binding);
      final session = DurableSession(dir, store: store, agent: binding);
      final result = await session.submit(
        newId(),
        'Review this',
        null,
        (_) async => false,
      );
      expect(result.answer, 'Reviewed.');
      expect(client.inventories, [
        {'history_search'},
      ]);
      await session.close();
      allowed = false;
      final restarted = DurableSession(dir, store: store, agent: binding);
      await expectLater(
        restarted.submit(newId(), 'Review again', null, (_) async => false),
        throwsStateError,
      );
      expect(client.inventories, hasLength(1));
      await restarted.close();
    },
  );

  test(
    'logical scopes preserve workspace keys and isolate parent sessions',
    () async {
      final sessions = Sessions(ExampleStore());
      final definition = AgentDefinition(
        name: 'proofreader',
        model: 'local/mock',
        instructions: 'Proofread a sentence.',
      );
      final root = definition.bind(workspace: 'tenant/workspace');
      expect(
        () => definition.bind(
          workspace: 'tenant/workspace',
          parent: 'unverified',
        ),
        throwsArgumentError,
      );
      final wrong = definition.bind(workspace: 'tenant/other');
      final id = await sessions.create(
        workspace: 'tenant/workspace',
        agent: root,
      );
      final session = DurableSession.stored(sessions.session(id), agent: root);
      expect((await session.read()).workspace, 'tenant/workspace');
      await session.close();
      await expectLater(
        DurableSession.stored(sessions.session(id), agent: wrong).read(),
        throwsStateError,
      );
    },
  );
  for (final stored in [false, true]) {
    test(
      'authorize queue reads, writes and retries (stored: $stored)',
      () async {
        final directory = Directory.systemTemp.createTempSync('named-queue-');
        addTearDown(() => directory.deleteSync(recursive: true));
        final workspace = directory.resolveSymbolicLinksSync();
        var allowed = true;
        AgentDefinition definition(String name) => AgentDefinition(
          name: name,
          model: 'local/mock',
          instructions: 'Short replies.',
        );
        final owner = definition('proofreader').bind(
          workspace: workspace,
          checkAuthority: () {
            if (!allowed) throw StateError('Revoked');
          },
        );
        final other = definition('copywriter').bind(workspace: workspace);
        final portable = Sessions(ExampleStore());
        final store = SessionStore(Directory('${directory.path}/sessions'));
        final id = stored
            ? await portable.create(workspace: workspace, agent: owner)
            : null;
        final file = stored ? null : store.create(directory, agent: owner);
        DurableSession open(AgentBinding? binding) => stored
            ? DurableSession.stored(portable.session(id!), agent: binding)
            : DurableSession(file!, agent: binding);
        final original = open(owner);
        final wrong = open(other);
        final unbound = open(null);
        await expectLater(wrong.queueAsync('foreign'), throwsStateError);
        await expectLater(unbound.queueAsync('foreign'), throwsStateError);
        expect((await original.read()).events, hasLength(1));
        final receipt = await original.queueAsync(
          'private draft',
          requestId: 'one',
        );
        final writer = await original.repository.open();
        try {
          expect(
            await original.queueAsync('private draft', requestId: 'one'),
            receipt,
          );
          await expectLater(
            wrong.queueAsync('private draft', requestId: 'one'),
            throwsStateError,
          );
          await expectLater(unbound.queuedInputAsync(), throwsStateError);
          await expectLater(wrong.cancelAsync('one'), throwsStateError);
        } finally {
          await writer.close();
        }
        if (file != null) expect(() => wrong.queuedInput, throwsStateError);
        allowed = false;
        await expectLater(original.queuedInputAsync(), throwsStateError);
        await expectLater(
          original.queueAsync('private draft', requestId: 'one'),
          throwsStateError,
        );
        allowed = true;
        await original.archiveAgent();
        await expectLater(original.queuedInputAsync(), throwsStateError);
        await expectLater(original.cancelPaused('one'), throwsStateError);
      },
    );
  }

  test(
    'named memory and client issuance are checked before model access',
    () async {
      final store = Sessions(ExampleStore());
      final original = _RecordingClient();
      final foreign = _RecordingClient();
      final memory = <String, String>{'proofreader': 'Private memory.'};
      final briefs = <String>[];
      AgentDefinition define(String name) => AgentDefinition(
        name: name,
        model: 'local/mock',
        instructions: 'Brief.',
        createClient: (_, instructions, _) {
          briefs.add(instructions);
          return name == 'proofreader' ? original : foreign;
        },
      );
      final definition = define('proofreader');
      var allowed = true;
      AgentBinding bind(AgentDefinition definition) => definition.bind(
        workspace: 'billing',
        memorySource: (scope) => memory[scope['name']],
        checkAuthority: () {
          if (!allowed) throw StateError('Revoked');
        },
      );
      final binding = bind(definition);
      final other = bind(define('copywriter'));
      final otherClient = other.buildClient();
      final id = await store.create(workspace: 'billing', agent: binding);
      final session = DurableSession.stored(store.session(id), agent: binding);
      await expectLater(
        session.submit(
          'wrong-client',
          'Private draft',
          null,
          (_) async => true,
          client: otherClient,
        ),
        throwsArgumentError,
      );
      await expectLater(
        session.inspectContext(
          1024,
          100,
          PolicyOptions(agent: binding),
          summarizer: otherClient,
        ),
        throwsArgumentError,
      );
      expect(other.readMemory(), isNull);
      expect(foreign.inventories, isEmpty);
      expect(
        (await session.submit(
          'right-client',
          'Private draft',
          null,
          (_) async => true,
        )).answer,
        'Reviewed.',
      );
      await session.close();
      final reopened = bind(definition);
      expect(reopened.readMemory(), 'Private memory.');
      expect(briefs.last, contains('Private memory.'));
      allowed = false;
      expect(reopened.readMemory, throwsStateError);
      expect(reopened.buildClient, throwsStateError);
    },
  );
  test(
    'live child resume inherits the parent identity, restrictions and budget',
    () async {
      final sessions = Sessions(ExampleStore());
      const workspace = 'tenant/shared';
      var parentAllowed = true;
      final parentRules = Rules(ExampleDocuments(), workspace);
      final childRules = Rules(ExampleDocuments(), workspace);
      const inheritedResource = 'host:catalog';
      var unblock = Completer<void>();
      final parentDefinition = AgentDefinition(
        name: 'coordinator',
        model: 'local/parent',
        instructions: 'Coordinate.',
        permissionMode: 'plan',
        tools: ['history_search', 'publish', 'mcp_invoke', 'ask_user'],
        mcp: ['notes'],
        createClient: (_, _, _) => _RecordingClient(wait: unblock.future),
      );
      final parentBinding = parentDefinition.bind(
        workspace: workspace,
        checkAuthority: () {
          if (!parentAllowed) throw StateError('Parent revoked');
        },
      );
      Future<(AgentParentAuthority, Future<TurnOutcome>)> startParent([
        String? previous,
      ]) async {
        final id =
            previous ??
            await sessions.create(workspace: workspace, agent: parentBinding);
        final parent = DurableSession.stored(
          sessions.session(id),
          agent: parentBinding,
        );
        addTearDown(parent.close);
        final ready = Completer<AgentParentAuthority>();
        final turn = parent.submit(
          newId(),
          'Coordinate',
          null,
          (_) async => false,
          policy: PolicyOptions(agent: parentBinding, storedRules: parentRules),
          disabled: {'ask_user'},
          tokenBudget: 500,
          outputReserve: 32,
          onEvent: (row) {
            if (row['type'] == 'runStarted')
              ready.complete(parent.authorizeChild());
          },
        );
        unawaited(
          turn.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
        );
        return (await ready.future, turn);
      }

      final (firstParent, firstTurn) = await startParent();
      final (secondParent, secondTurn) = await startParent();
      addTearDown(() {
        if (!unblock.isCompleted) unblock.complete();
      });
      final inventories = <Set<String>>[];
      final definition = AgentDefinition(
        name: 'proofreader',
        model: 'local/child',
        instructions: 'Proofread.',
        permissionMode: 'bypassPermissions',
        tools: [
          'history_search',
          'publish',
          'mcp_invoke',
          'ask_user',
          'child_only',
        ],
        mcp: ['notes'],
        createClient: (_, _, _) =>
            _RecordingClient(output: inventories, reportedTokens: 415),
      );
      final binding = definition.bind(
        workspace: workspace,
        parentAuthority: firstParent,
      );
      final gate = await HarnessPolicy.hosted(
        PolicyOptions(agent: binding, storedRules: childRules),
        workspace,
      ).initialize();
      final resource = CapabilityResource(inheritedResource, '1');
      expect(gate.canDiscover('history_search', resource), isTrue);
      await parentRules.add({
        'effect': 'deny',
        'scope': {'kind': 'any'},
      }, 'parent-deny');
      await gate.refreshRules();
      expect(gate.canDiscover('history_search', resource), isFalse);
      final id = await sessions.create(workspace: workspace, agent: binding);
      final repository = sessions.session(id);
      final wrong = definition.bind(
        workspace: workspace,
        parentAuthority: secondParent,
      );
      await expectLater(
        DurableSession.stored(repository, agent: wrong).read(),
        throwsStateError,
      );
      var writes = 0;
      final child = DurableSession.stored(repository, agent: binding);
      final result = await child.submit(
        'child-first',
        'Proofread',
        null,
        (_) async => true,
        outputReserve: 16,
        tools: {
          'child_only': Tool((_) {
            writes++;
            return {'status': 'ok'};
          }),
          'publish': Tool((_) {
            writes++;
            return {'status': 'ok'};
          }, meta: ToolMeta('publish', '1.0.0', SideEffect.write)),
          'mcp_invoke': Tool((_) {
            writes++;
            return {'status': 'ok'};
          }, meta: ToolMeta('mcp_invoke', '1.0.0', SideEffect.exec)),
        },
      );
      expect(result.answer, 'Reviewed.');
      expect(inventories.single, isEmpty);
      expect(writes, 0);
      await child.close();

      final later = definition.bind(
        workspace: workspace,
        parentAuthority: firstParent,
      );
      final reopened = DurableSession.stored(repository, agent: later);
      expect(
        (await reopened.read()).finishes.values.single['answer'],
        'Reviewed.',
      );
      final exhausted = await reopened.submit(
        'child-budget',
        'Spend more',
        null,
        (_) async => false,
        outputReserve: 16,
      );
      expect(exhausted.status, 'paused');
      expect((await reopened.read()).pause?['reason'], 'tokenBudget');
      expect(inventories, hasLength(1));
      parentAllowed = false;
      await expectLater(reopened.read(), throwsStateError);
      await expectLater(
        reopened.submit(
          'after-revoke',
          'Do not send',
          null,
          (_) async => false,
        ),
        throwsStateError,
      );
      await reopened.close();
      unblock.complete();
      await Future.wait([firstTurn, secondTurn]);
      parentAllowed = true;
      final expired = DurableSession.stored(repository, agent: binding);
      await expectLater(expired.read(), throwsStateError);
      await expectLater(expired.queueAsync('expired'), throwsStateError);
      await expectLater(
        expired.submit('after-parent', 'Do not send', null, (_) async => false),
        throwsStateError,
      );
      expect(inventories, hasLength(1));
      unblock = Completer<void>();
      final (renewed, renewedTurn) = await startParent(firstParent.sessionId);
      final fresh = definition.bind(
        workspace: workspace,
        parentAuthority: renewed,
      );
      final renewedChild = DurableSession.stored(repository, agent: fresh);
      addTearDown(renewedChild.close);
      expect(
        (await renewedChild.read()).finishes.values.first['answer'],
        'Reviewed.',
      );
      unblock.complete();
      await renewedTurn;
      await expectLater(renewedChild.read(), throwsStateError);
    },
  );

  for (final stored in [false, true]) {
    for (final revoke in [false, true]) {
      test(
        'dispatch rechecks after toolStarted (stored: $stored, revoke: $revoke)',
        () async {
          final root = Directory.systemTemp.createTempSync('named-dispatch-');
          addTearDown(() => root.deleteSync(recursive: true));
          var active = true, starts = 0;
          final output = File('${root.path}/published');
          final binding =
              AgentDefinition(
                name: 'proofreader',
                model: 'local/mock',
                instructions: 'Approve the fixture.',
                permissionMode: 'bypassPermissions',
                tools: ['publish'],
                createClient: (_, _, _) => _RecordingClient(callTool: true),
              ).bindDirectory(
                root,
                checkAuthority: () {
                  if (!active) throw const FormatException('Revoked');
                },
              );
          final fileSessions = SessionStore(Directory('${root.path}/sessions'));
          final storedSessions = Sessions(ExampleStore());
          final session = stored
              ? DurableSession.stored(
                  storedSessions.session(
                    await storedSessions.create(
                      workspace: root.resolveSymbolicLinksSync(),
                      agent: binding,
                    ),
                  ),
                  agent: binding,
                )
              : DurableSession(
                  fileSessions.create(root, agent: binding),
                  agent: binding,
                );
          final policy = PolicyOptions(
            agent: binding,
            permissionMode: 'bypassPermissions',
            capabilities: (_) => {
              'publish': Tool(
                (_) {
                  output.writeAsStringSync('once\n', mode: FileMode.append);
                  return {'status': 'ok'};
                },
                meta: ToolMeta(
                  'publish',
                  '1.0.0',
                  SideEffect.write,
                  resourceKind: 'capability',
                ),
                resolveCapability: (_) =>
                    CapabilityResource('publish', 'fixture-1'),
              ),
            },
          );
          Future<TurnOutcome> submit() => session.submit(
            'publish',
            'Publish once',
            null,
            (_) async => true,
            policy: policy,
            onEvent: (event) {
              if (event['type'] == 'toolStarted' &&
                  event['name'] == 'publish') {
                starts++;
                if (revoke) active = false;
              }
            },
          );
          if (revoke) {
            await submit().catchError((Object error) {
              if (error is! FormatException) throw error;
              return TurnOutcome('revoked', 'failed', 1);
            });
            expect(output.existsSync(), isFalse);
            expect(active, isFalse);
            await expectLater(submit(), throwsFormatException);
          } else {
            expect((await submit()).answer, 'Reviewed.');
            expect((await submit()).duplicate, isTrue);
            expect(output.readAsLinesSync(), ['once']);
          }
          expect(starts, 1);
          await session.close();
        },
      );
    }
  }
}

class _RecordingClient implements ModelClient {
  _RecordingClient({
    this.wait,
    this.output,
    this.reportedTokens,
    this.callTool = false,
  });
  final Future<void>? wait;
  final List<Set<String>>? output;
  final int? reportedTokens;
  final bool callTool;
  final inventories = <Set<String>>[];

  @override
  String get adapter => 'fixture';

  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    inventories.add(schemas.keys.toSet());
    output?.add(schemas.keys.toSet());
    if (wait case final blocked?) await Future.any([blocked, cancel.signal]);
    if (callTool && !history.any((message) => message['role'] == 'tool')) {
      yield CallFragment(0, '{}', name: 'publish', id: 'publish');
      yield AttemptCompleted('toolUse', 'call');
      return;
    }
    if (reportedTokens != null) {
      yield UsageReported({'inputTokens': reportedTokens, 'outputTokens': 0});
    }
    yield TextDelta('Reviewed.');
    yield AttemptCompleted('endTurn', 'answer');
  }
}

class _ResponseFixture implements ModelClient, StreamingMode {
  _ResponseFixture(this.streaming, this.transition);
  @override
  final bool streaming;
  final void Function(String) transition;
  @override
  String get adapter => 'response-fixture';
  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    yield UsageReported({'inputTokens': 12, 'outputTokens': 4});
    transition('first');
    yield TextDelta('Prefix ');
    transition('last');
    yield TextDelta('private suffix');
    yield AttemptCompleted('endTurn', 'answer');
  }
}

class _SummaryFixture implements ModelClient {
  int requests = 0;
  @override
  String get adapter => 'summary-fixture';
  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    requests++;
    yield TextDelta(
      history.last['origin'] == 'compaction'
          ? '{"goal":"Review","notes":"","progress":[],"decisions":[],"openItems":[],"files":[]}'
          : 'Detailed assistant evidence. ' * 350,
    );
    yield AttemptCompleted('endTurn', 'answer');
  }
}
