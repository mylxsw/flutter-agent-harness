import 'dart:async';
import 'dart:io';
import 'dart:convert';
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

class _Authority extends ExampleDocuments {
  bool pinned = false;
  @override
  Future<T> transact<T>(
    JournalKey key,
    ({T result, Json? replacement}) Function(Json?) change,
  ) async {
    if (pinned) throw SessionBusy();
    return super.transact(key, change);
  }
}

class _Delayed extends ExampleDocuments {
  final staged = Completer<void>(), commit = Completer<void>();
  @override
  Future<T> transact<T>(
    JournalKey key,
    ({T result, Json? replacement}) Function(Json?) change,
  ) async {
    final update = change(jsonDecode(values[key] ?? 'null') as Json?);
    if (!staged.isCompleted) {
      staged.complete();
      await commit.future;
    }
    if (update.replacement != null)
      values[key] = jsonEncode(update.replacement);
    return update.result;
  }

  @override
  Future<T> transactWithAuthority<T>(
    JournalKey key,
    DocumentStore authority,
    JournalKey guard,
    ({T result, Json? replacement}) Function(Json?, Json?) change,
  ) async {
    final rules = authority as _Authority;
    rules.pinned = true;
    try {
      return await super.transactWithAuthority(key, rules, guard, change);
    } finally {
      rules.pinned = false;
    }
  }
}

class _Returning extends ExampleDocuments {
  final entered = Completer<void>(), release = Completer<void>();
  late bool Function() locked;
  @override
  Future<T> transact<T>(
    JournalKey key,
    ({T result, Json? replacement}) Function(Json?) change,
  ) async {
    final result = await super.transact(key, change);
    if (key.collection == 'rules' && locked() && !entered.isCompleted) {
      entered.complete();
      await release.future;
    }
    return result;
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
  test(
    'absolute rule scope must match the filesystem used to verify rules',
    () {
      expect(
        () => RuleStore(home, scope, workspace: Workspace(root)),
        throwsArgumentError,
      );
    },
  );
  test('file memory cannot be stored in the private work directory', () async {
    Process.runSync('chmod', ['700', work.path]);
    final id = await sessions.create();
    final s = DurableSession.stored(
      sessions.session(id),
      suppliedWorkspace: work,
    );
    addTearDown(s.close);
    await s.submit(
      'start',
      'hello',
      (_, _) async => Reply.answer('ok'),
      (_) async => true,
    );
    final memory = await MemoryStore(work).bind(sessions, id);
    await expectLater(
      memory.invoke(
        'memory_remember',
        {'text': 'blue'},
        policy: HarnessPolicy.hosted(PolicyOptions(), scope),
        operation: newId(),
        approve: (_) async => true,
      ),
      throwsA(
        isA<ToolFailure>().having(
          (e) => e.reason,
          'reason',
          'invalidMemoryLocation',
        ),
      ),
    );
    expect(work.listSync(), isEmpty);
  });
  test('first binding and old memory transaction cannot overlap', () async {
    final docs = _Waiting();
    final id = await sessions.create();
    final host = await MemoryStore.stored(
      docs,
      namespace: 'app',
    ).bind(sessions, id);
    final gate = HarnessPolicy.hosted(PolicyOptions(), id);
    Future<Json> write() => host.invoke(
      'memory_remember',
      {'text': 'blue'},
      policy: gate,
      operation: newId(),
      approve: (_) async => true,
    );
    final pending = write();
    await docs.entered.future;
    final other = DurableSession.stored(
      sessions.session(id),
      suppliedWorkspace: work,
    );
    addTearDown(other.close);
    Future<TurnOutcome> bind() => other.submit(
      'bind',
      'ok',
      (_, _) async => Reply.answer('done'),
      (_) async => true,
    );
    try {
      await expectLater(bind(), throwsA(isA<SessionBusy>()));
    } finally {
      docs.go.complete();
      await pending;
    }
    expect((await bind()).status, 'completed');
    await expectLater(write(), throwsA(isA<ToolFailure>()));
    expect(db.owners, isEmpty);
  });
  test('direct file graph requires a real directory', () async {
    Process.runSync('chmod', ['700', work.path]);
    MemoryHost open(Object directory) => MemoryStore(work).graph(
      directory,
      run: newId(),
      task: 'test',
      session: newId(),
      attempt: 1,
      role: 'coding',
      roleRevision: '1',
      writable: true,
      admitted: {},
      active: () => true,
    );
    expect(() => open(work.path), throwsArgumentError);
    await expectLater(
      open(work).invoke(
        'memory_remember',
        {'text': 'blue'},
        policy: HarnessPolicy.hosted(PolicyOptions(), scope),
        operation: newId(),
        approve: (_) async => true,
      ),
      throwsA(
        isA<ToolFailure>().having(
          (e) => e.reason,
          'reason',
          'invalidMemoryLocation',
        ),
      ),
    );
    expect(work.listSync(), isEmpty);
  });
  for (final operation in ['remember', 'recall', 'maintenance']) {
    test(
      'file memory $operation finishes under authority before delayed response',
      () async {
        final docs = _Returning();
        final rules = Rules(docs, scope);
        final gate = HarnessPolicy.hosted(
          PolicyOptions(storedRules: rules),
          scope,
        );
        final dir = Directory('${root.path}/private');
        final memory = await MemoryStore(
          dir,
        ).bind(sessions, await sessions.create(workspace: scope));
        docs.locked = () => false;
        Future<Json> write() => memory.invoke(
          'memory_remember',
          {'text': 'blue'},
          policy: gate,
          operation: newId(),
          approve: (_) async => true,
        );
        if (operation != 'remember') await write();
        docs.locked = () =>
            dir.existsSync() &&
            dir.listSync().whereType<Directory>().isNotEmpty;
        // Only delay the last, locked read. Earlier refreshes run before
        // beforeExecution returns and before the memory lock is acquired.
        var reads = 0;
        final hasPartition = docs.locked;
        docs.locked = () => ++reads >= 3 && hasPartition();
        Future<void> issue() async {
          if (operation == 'remember') await write();
          if (operation == 'recall')
            expect(
              (await memory.invoke(
                'memory_recall',
                {'query': 'blue'},
                policy: gate,
                operation: newId(),
              ))['matches'],
              hasLength(1),
            );
          if (operation == 'maintenance')
            await memory.maintenance(policy: gate).compact();
        }

        final pending = issue();
        await Future.any([docs.entered.future, pending]);
        try {
          expect(docs.entered.isCompleted, true);
          await rules.add({
            'effect': 'deny',
            'scope': {'kind': 'any'},
          }, 'deny');
          expect(
            dir
                .listSync(recursive: true)
                .whereType<File>()
                .where((f) => f.path.endsWith('snapshot.json')),
            hasLength(1),
          );
        } finally {
          docs.release.complete();
          await pending;
        }
        await expectLater(issue(), throwsA(isA<ToolFailure>()));
      },
    );
  }
  for (final fileRules in [true, false]) {
    for (final fail in [true, false]) {
      test(
        'keep authority through asynchronous commit fileRules=$fileRules rollback=$fail',
        () async {
          final storage = _Delayed();
          final authority = _Authority();
          final rules = Rules(authority, scope);
          final gate = HarnessPolicy.hosted(
            fileRules
                ? PolicyOptions(policyHome: home)
                : PolicyOptions(storedRules: rules),
            scope,
          );
          final memory = await MemoryStore.stored(
            storage,
            namespace: 'private',
          ).bind(sessions, await sessions.create(workspace: scope));
          final op = newId();
          Future<Json> write() => memory.invoke(
            'memory_remember',
            {'text': 'blue'},
            policy: gate,
            operation: op,
            approve: (_) async => true,
          );
          final deny = {
            'effect': 'deny',
            'scope': {'kind': 'any'},
          };
          Future<void> revoke() async {
            if (fileRules) {
              RuleStore(home, scope).add(deny, 'deny');
            } else {
              await rules.add(deny, 'deny');
            }
          }

          final pending = write();
          await Future.any([pending, storage.staged.future]);
          expect(storage.values, isEmpty);
          try {
            await expectLater(
              revoke(),
              throwsA(fileRules ? isA<SessionBusy>() : isA<HostFailure>()),
            );
          } finally {
            if (fail) {
              final failed = expectLater(pending, throwsA(isA<HostFailure>()));
              storage.commit.completeError(StateError('rollback'));
              await failed;
              expect(storage.values, isEmpty);
            } else {
              storage.commit.complete();
              await pending;
            }
          }
          expect((await write())['duplicate'] == true, !fail);
          await revoke();
          await expectLater(
            write(),
            throwsA(
              isA<ToolFailure>().having(
                (e) => e.reason,
                'reason',
                'memoryDenied',
              ),
            ),
          );
        },
      );
    }
  }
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
      var policy = HarnessPolicy.hosted(PolicyOptions(), id);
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
      await expectLater(remember(first), throwsA(isA<ToolFailure>()));
      await expectLater(remember(second), throwsA(isA<ToolFailure>()));
      policy = HarnessPolicy.hosted(PolicyOptions(), scope);
      expect(await remember(second), {...result, 'duplicate': true});
      final pathPolicy = HarnessPolicy.hosted(PolicyOptions(), scope);
      final legacy = await store.bind(sessions, id, useLegacyFileRoot: true);
      expect(legacy.resource, isNot(second.resource));
      final legacyOp = newId();
      final saved = await legacy.invoke(
        'memory_remember',
        {'text': 'amber'},
        operation: legacyOp,
        approve: (_) async => true,
        policy: pathPolicy,
      );
      final pathAgain = await store.bind(sessions, id, useLegacyFileRoot: true);
      expect(
        await pathAgain.invoke(
          'memory_remember',
          {'text': 'amber'},
          operation: legacyOp,
          approve: (_) async => true,
          policy: pathPolicy,
        ),
        {...saved, 'duplicate': true},
      );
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
