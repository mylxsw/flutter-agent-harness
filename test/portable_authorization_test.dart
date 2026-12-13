import 'dart:async';
import 'dart:io';
import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleStore, ExampleDocuments;
import 'graph_test.dart' show policy, plan;

class _Documents extends ExampleDocuments {
  Future<void> Function()? wait;
  bool loseResponse = false;
  @override
  Future<T> transact<T>(
    JournalKey key,
    ({T result, Json? replacement}) Function(Json?) change,
  ) async {
    if (key.collection == 'memory') await wait?.call();
    final before = values[key];
    final result = await super.transact<T>(key, change);
    if (key.collection == 'rules' && loseResponse && values[key] != before) {
      loseResponse = false;
      throw StateError('lost response');
    }
    return result;
  }
}

void main() {
  late _Documents docs;
  late Sessions sessions;
  late ExampleStore db;
  late Rules rules;
  late HarnessPolicy gate;
  late MemoryHost host;
  final deny = {
    'effect': 'deny',
    'scope': {'kind': 'any'},
  };
  setUp(() async {
    docs = _Documents();
    db = ExampleStore();
    sessions = Sessions(db);
    rules = Rules(docs, 'tenant');
    gate = HarnessPolicy.hosted(PolicyOptions(storedRules: rules), 'tenant');
    host = await MemoryStore.stored(
      docs,
      namespace: 'app',
    ).bind(sessions, await sessions.create(workspace: 'tenant'));
  });
  test('first use maintenance and snapshot', () async {
    await host.maintenance(policy: gate).compact();
    expect((await gate.initialize()).snapshot(), isNotEmpty);
  });
  for (final operation in [
    'memory_remember',
    'memory_recall',
    'memory_maintain',
  ]) {
    test('deny committed while waiting for $operation', () async {
      final entered = Completer<void>(), release = Completer<void>();
      docs.wait = () async {
        entered.complete();
        await release.future;
      };
      final run = operation == 'memory_maintain'
          ? host.maintenance(policy: gate).compact()
          : host.invoke(
              operation,
              {operation == 'memory_recall' ? 'query' : 'text': 'hello'},
              policy: gate,
              operation: newId(),
              approve: (_) async => true,
            );
      final done = expectLater(
        run,
        throwsA(
          isA<ToolFailure>().having((e) => e.reason, 'reason', 'memoryDenied'),
        ),
      );
      await entered.future;
      await rules.add(deny, 'deny');
      release.complete();
      await done;
      expect(docs.values.keys.where((k) => k.collection == 'memory'), isEmpty);
    });
  }
  test('identical simultaneous memory operations have one receipt', () async {
    final request = newId();
    final results = await Future.wait(
      List.generate(
        5,
        (_) => host.invoke(
          'memory_remember',
          {'text': 'example'},
          policy: gate,
          operation: request,
          approve: (_) async => true,
        ),
      ),
    );
    expect(results.where((r) => r['duplicate'] == true), hasLength(4));
  });
  test(
    'duplicate receipts survive revocation, scoped to input and operation',
    () async {
      final rule = {
        ...deny,
        'role': 'coding',
        'toolMajor': 1,
        'scope': {
          'kind': 'any',
          'meta': {'a': 1, 'b': 2},
        },
      };
      final id = (await rules.add(rule, 'a'))['ruleId'];
      final duplicate = await rules.add({
        ...rule,
        'scope': {
          'meta': {'b': 2, 'a': 1},
          'kind': 'any',
        },
      }, 'b');
      expect(duplicate['duplicate'], true);
      await rules.revoke(id, 'undo');
      await rules.revoke(id, 'undo2');
      expect((await rules.add(rule, 'b'))['ruleId'], id);
      expect(await rules.list(), isEmpty);
      final other = (await rules.add(deny, 'c'))['ruleId'];
      for (final request in ['a', 'b', 'undo', 'undo2']) {
        await expectLater(rules.revoke(other, request), throwsFormatException);
        await expectLater(
          rules.add({...rule, 'role': 'reviewer'}, request),
          throwsFormatException,
        );
        await expectLater(
          rules.add({...rule, 'toolMajor': 2}, request),
          throwsFormatException,
        );
      }
      expect(await Rules(docs, 'other').list(), isEmpty);
      expect((await rules.list()).single['ruleId'], other);
    },
  );
  for (final failure in [
    'workspaceGrantRequested',
    'rules',
    'approvalDecided',
  ]) {
    test(
      'recover grant at $failure without duplicating or executing it',
      () async {
        final root = Directory.systemTemp.createTempSync();
        addTearDown(() => root.deleteSync(recursive: true));
        final files = Workspace(root);
        final id = await sessions.create(workspace: files.root);
        final session = DurableSession.stored(
          sessions.session(id),
          suppliedWorkspace: root,
        );
        addTearDown(session.close);
        final store = Rules(docs, files.root, workspace: files);
        final options = PolicyOptions(
          storedRules: store,
          decide: (_) async => 'workspace',
        );
        db.beforeCommit = (batch) async {
          if (batch.rows.any((r) => r['type'] == failure))
            throw StateError('failed $failure');
        };
        docs.loseResponse = failure == 'rules';
        var calls = 0;
        final run = session.submit(
          'req',
          'create',
          (_, _) async => ++calls == 1
              ? Reply.call('write_file', {'path': 'a.txt', 'content': 'x'})
              : Reply.answer('end'),
          (_) async => true,
          policy: options,
        );
        await expectLater(
          run,
          throwsA(failure == 'rules' ? isA<HostFailure>() : isA<StateError>()),
        );
        expect(File('${root.path}/a.txt').existsSync(), false);
        expect(calls, 1);
        db.beforeCommit = null;
        expect(
          await store.list(),
          hasLength(failure == 'workspaceGrantRequested' ? 0 : 1),
        );
        await session.recover(policy: options);
        await session.recover(policy: options);
        if (failure != 'workspaceGrantRequested') {
          final history = (await session.read()).events;
          final intent = history.singleWhere(
            (e) => e['type'] == 'workspaceGrantRequested',
          );
          final ack = history.singleWhere(
            (e) => e['type'] == 'approvalDecided',
          );
          expect(ack['operationId'], intent['operationId']);
          expect(ack['ruleId'], (await store.list()).single['ruleId']);
          expect(
            (await store.history()).single['requestId'],
            intent['operationId'],
          );
        }
      },
    );
  }
  test('invalid graph bindings fail at construction and replay', () async {
    final root = Directory.systemTemp.createTempSync();
    addTearDown(() => root.deleteSync(recursive: true));
    final stored = MemoryStore.stored(docs, namespace: 'app');
    expect(
      () => GraphMemory(stored, root, {}, policyFor: (_, _) => gate),
      throwsArgumentError,
    );
    expect(
      () => GraphMemory.stored(
        MemoryStore(root),
        'tenant',
        {},
        policyFor: (role, _) =>
            HarnessPolicy.hosted(PolicyOptions(role: role), 'tenant'),
      ),
      throwsArgumentError,
    );
    final config = GraphMemory.stored(
      stored,
      'tenant',
      {},
      policyFor: (role, _) =>
          HarnessPolicy.hosted(PolicyOptions(role: role), 'tenant'),
    );
    expect(
      () => GraphStore(root, policy, {}, memory: config),
      throwsArgumentError,
    );
    final graph = GraphStore.stored(db, policy, {
      'read': (w) async => {'report': 'ok'},
      'join': (w) async => {'out': 'ok'},
    }, memory: config);
    await graph.runPlan('demo', plan(snapshot: false));
    db
            .data[(collection: 'graphs', id: 'demo')]!
            .rows
            .first['memory']['backend'] =
        'file';
    await expectLater(graph.resume('demo'), throwsFormatException);
  });
}
