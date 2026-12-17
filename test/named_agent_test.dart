import 'dart:async';
import 'dart:io';

import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';

import '../example/portable.dart' show ExampleStore;

void main() {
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
      final unblock = Completer<void>();
      final parentDefinition = AgentDefinition(
        name: 'coordinator',
        model: 'local/parent',
        instructions: 'Coordinate.',
        permissionMode: 'plan',
        tools: ['history_search', 'publish', 'mcp_invoke'],
        mcp: ['notes'],
        createClient: (_, _, _) => _RecordingClient(wait: unblock.future),
      );
      final parentBinding = parentDefinition.bind(
        workspace: workspace,
        checkAuthority: () {
          if (!parentAllowed) throw StateError('Parent revoked');
        },
      );
      Future<(AgentParentAuthority, Future<TurnOutcome>)> startParent() async {
        final id = await sessions.create(
          workspace: workspace,
          agent: parentBinding,
        );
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
        tools: ['history_search', 'publish', 'mcp_invoke'],
        mcp: ['notes'],
        createClient: (_, _, _) =>
            _RecordingClient(output: inventories, reportedTokens: 415),
      );
      final binding = definition.bind(
        workspace: workspace,
        parentAuthority: firstParent,
      );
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
      expect(inventories.single, {'history_search'});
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
