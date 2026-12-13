import 'dart:async';
import 'dart:io';
import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleStore, ExampleDocuments;

class _Waiting extends ExampleDocuments {
  final entered = Completer<void>(), go = Completer<void>();
  @override
  Future<T> transact<T>(
    JournalKey key,
    ({T result, Json? replacement}) Function(Json?) change,
  ) async {
    if (key.collection == 'memory' && !entered.isCompleted) {
      entered.complete();
      await go.future;
    }
    return super.transact(key, change);
  }
}

void main() {
  late Directory root, work, home;
  late String scope;
  late ExampleStore db;
  late Sessions sessions;
  setUp(() {
    root = Directory.systemTemp.createTempSync('modules-');
    work = Directory('${root.path}/work')..createSync();
    home = Directory('${root.path}/rules');
    scope = work.resolveSymbolicLinksSync();
    db = ExampleStore();
    sessions = Sessions(db);
  });
  tearDown(() => root.deleteSync(recursive: true));
  for (final denied in [true, false]) {
    test('stored session with default file rules denied=$denied', () async {
      final rules = RuleStore(home, scope);
      if (denied)
        rules.add({
          'effect': 'deny',
          'scope': {'kind': 'any'},
        }, 'deny');
      final id = await sessions.create();
      DurableSession open() =>
          DurableSession.stored(sessions.session(id), suppliedWorkspace: work);
      final s = open();
      addTearDown(s.close);
      var decisions = 0;
      final options = PolicyOptions(
        policyHome: home,
        decide: (_) async {
          decisions++;
          return 'workspace';
        },
      );
      await s.inspectContext(10000, 100, options);
      if (!denied)
        db.beforeCommit = (data) async {
          if (data.rows.any((e) => e['type'] == 'approvalDecided'))
            throw StateError('lost session receipt');
        };
      final result = s.submit(
        'start',
        'write',
        (h, _) async => h.last['role'] == 'tool'
            ? Reply.answer('ok')
            : Reply.call('write_file', {'path': 'sample', 'content': 'hi'}),
        (_) async => true,
        policy: options,
      );
      if (denied) {
        await result;
        expect(
          (await s.read()).events.singleWhere(
            (e) => e['type'] == 'policyEvaluated',
          )['verdict'],
          'deny',
        );
        expect(decisions, 0);
      } else {
        await expectLater(result, throwsStateError);
        db.beforeCommit = null;
        expect(decisions, 1);
        expect(rules.history().single['effect'], 'allow');
        final reopened = open();
        addTearDown(reopened.close);
        await expectLater(
          reopened.recover(
            policy: PolicyOptions(policyHome: Directory('${root.path}/other')),
          ),
          throwsA(isA<GrantRecoveryRequired>()),
        );
        await reopened.recover(policy: options);
        await reopened.recover(policy: options);
        expect(
          (await reopened.read()).events
              .where((e) => e['type'] == 'approvalDecided')
              .single['ruleId'],
          rules.history().single['ruleId'],
        );
      }
      expect(File('${work.path}/sample').existsSync(), isFalse);
    });
  }
  for (final file in [false, true]) {
    test('stable memory across first file binding file=$file', () async {
      final id = await sessions.create();
      final store = file
          ? MemoryStore(Directory('${root.path}/private'))
          : MemoryStore.stored(ExampleDocuments(), namespace: 'app');
      final policy = HarnessPolicy.hosted(PolicyOptions(), id);
      final first = await store.bind(sessions, id);
      final op = newId();
      Future<Json> remember(MemoryHost memory) => memory.invoke(
        'memory_remember',
        {'text': 'blue'},
        policy: policy,
        operation: op,
        approve: (_) async => true,
      );
      final result = await remember(first);
      final s = DurableSession.stored(
        sessions.session(id),
        suppliedWorkspace: work,
      );
      addTearDown(s.close);
      await s.submit(
        'start',
        'hello',
        (_, _) async => Reply.answer('done'),
        (_) async => true,
      );
      final second = await store.bind(sessions, id);
      expect(second.resource, first.resource);
      expect(await remember(second), {...result, 'duplicate': true});
      final pathPolicy = HarnessPolicy.hosted(PolicyOptions(), scope);
      final legacy = await store.bind(sessions, id, useLegacyFileRoot: true);
      expect(legacy.resource, isNot(second.resource));
      final saved = await legacy.invoke(
        'memory_remember',
        {'text': 'amber'},
        operation: newId(),
        approve: (_) async => true,
        policy: pathPolicy,
      );
      final pathAgain = await store.bind(sessions, id, useLegacyFileRoot: true);
      final amber = await pathAgain.invoke(
        'memory_recall',
        {'query': 'amber'},
        operation: newId(),
        policy: pathPolicy,
      );
      expect(amber['matches'].single['id'], saved['id']);
      expect(
        (await second.invoke(
          'memory_recall',
          {'query': 'blue'},
          policy: policy,
          operation: newId(),
        ))['matches'],
        hasLength(1),
      );
    });
  }
  test(
    'distinct rule and memory authorities support commit, maintenance and reopen',
    () async {
      final rules = Rules(ExampleDocuments(), 'tenant');
      final id = await sessions.create(workspace: 'tenant');
      final docs = ExampleDocuments();
      Future<MemoryHost> open() =>
          MemoryStore.stored(docs, namespace: 'app').bind(sessions, id);
      final policy = HarnessPolicy.hosted(
        PolicyOptions(storedRules: rules),
        'tenant',
      );
      await (await open()).invoke(
        'memory_remember',
        {'text': 'blue'},
        operation: newId(),
        approve: (_) async => true,
        policy: policy,
      );
      final again = await open();
      await again.maintenance(policy: policy).compact();
      expect(
        (await again.invoke(
          'memory_recall',
          {'query': 'blue'},
          operation: newId(),
          policy: policy,
        ))['matches'],
        hasLength(1),
      );
    },
  );
  test('distinct authorities recheck deny after memory lock', () async {
    final docs = _Waiting();
    final rules = Rules(ExampleDocuments(), 'tenant');
    final gate = HarnessPolicy.hosted(
      PolicyOptions(storedRules: rules),
      'tenant',
    );
    final memory = await MemoryStore.stored(
      docs,
      namespace: 'app',
    ).bind(sessions, await sessions.create(workspace: 'tenant'));
    final pending = expectLater(
      memory.invoke(
        'memory_remember',
        {'text': 'blue'},
        operation: newId(),
        approve: (_) async => true,
        policy: gate,
      ),
      throwsA(
        isA<ToolFailure>().having((e) => e.reason, 'reason', 'memoryDenied'),
      ),
    );
    await Future.any([pending, docs.entered.future]);
    await rules.add({
      'effect': 'deny',
      'scope': {'kind': 'any'},
    }, 'deny');
    docs.go.complete();
    await pending;
    expect(docs.values, isEmpty);
  });
}
