import 'dart:io';

import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';

import '../example/portable.dart' show ExampleStore;

void main() {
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
      final root = definition.bind(
        workspace: 'tenant/workspace',
        parent: 'parent-a',
      );
      final wrong = definition.bind(
        workspace: 'tenant/workspace',
        parent: 'parent-b',
      );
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
}

class _RecordingClient implements ModelClient {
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
    yield TextDelta('Reviewed.');
    yield AttemptCompleted('endTurn', 'answer');
  }
}
