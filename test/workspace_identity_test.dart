import 'dart:io';
import 'dart:async';
import 'package:path/path.dart' as p;
import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleStore, ExampleDocuments;

class _Search implements ModelClient {
  _Search({this.read = false});
  final bool read;
  @override
  String get adapter => 'search';
  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    if (history.last['role'] == 'tool') {
      yield TextDelta(
        read ? history.last['result']['content'] ?? 'unavailable' : 'done',
      );
      yield AttemptCompleted('endTurn', 'stop');
    } else {
      yield CallFragment(
        0,
        read ? '{"path":"note"}' : '{"query":"hello"}',
        name: read ? 'read_file' : 'history_search',
        id: 'search',
      );
      yield AttemptCompleted('toolUse', 'tool_use');
    }
  }
}

void main() {
  late Directory root, work, other;
  late ExampleStore db;
  late Sessions sessions;
  setUp(() {
    root = Directory.systemTemp.createTempSync('roots-');
    work = Directory('${root.path}/fixture-one')..createSync();
    other = Directory('${root.path}/two')..createSync();
    db = ExampleStore();
    sessions = Sessions(db);
  });
  tearDown(() => root.deleteSync(recursive: true));
  Future<TurnOutcome> write(
    DurableSession s, {
    PolicyOptions? policy,
    Map<String, Tool> tools = const {},
  }) => s.submit(
    newId(),
    'create',
    (history, _) async => history.last['role'] == 'tool'
        ? Reply.answer('done')
        : Reply.call('write_file', {'path': 'note', 'content': 'sample'}),
    (_) async => true,
    policy: policy,
    tools: tools,
  );
  void failAt(String type) {
    db.beforeCommit = (batch) async {
      if (batch.rows.any((e) => e['type'] == type))
        throw StateError('lost $type');
    };
  }

  test('a branch keeps policy audit but uses its own scope', () async {
    final id = await sessions.create();
    final parent = DurableSession.stored(sessions.session(id));
    addTearDown(parent.close);
    await parent.submit(
      'first',
      'hello',
      null,
      (_) async => true,
      client: _Search(),
      policy: PolicyOptions(),
    );
    final rows = (await parent.read()).events;
    final branch = await sessions.branch(
      id,
      rows.lastWhere((e) => e['type'] == 'modelResponded')['sequence'],
    );
    final child = DurableSession.stored(sessions.session(branch));
    addTearDown(child.close);
    final policy = PolicyOptions(
      storedRules: Rules(ExampleDocuments(), branch),
    );
    await child.inspectContext(10000, 100, policy);
    await child.submit(
      'again',
      'hi',
      (_, _) async => Reply.answer('ok'),
      (_) async => true,
      policy: policy,
    );
    expect(
      (await child.read()).events.firstWhere(
        (e) => e['type'] == 'policyEvaluated',
      )['workspace'],
      id,
    );
    expect(
      (await MemoryStore.stored(
        ExampleDocuments(),
        namespace: 'app',
      ).bind(sessions, branch)).workspace,
      branch,
    );
  });

  for (final relative in [false, true])
    test(
      'parent dispatch intent keeps the admitted file root relative=$relative',
      () async {
        final engine = await HarnessEngine.stored(db, namespace: 'children');
        addTearDown(engine.close);
        final id = await sessions.create();
        final session = DurableSession.stored(
          sessions.session(id),
          suppliedWorkspace: work,
        );
        addTearDown(session.close);
        final original = work.resolveSymbolicLinksSync();
        var calls = 0;
        db.beforeCommit = (batch) async {
          if (batch.rows.any((e) => e['type'] == 'taskDispatchRequested')) {
            work.renameSync('${root.path}/previous');
            Link(work.path).createSync(other.path);
          }
        };
        await session.submit(
          'one',
          'go',
          (history, _) async => history.last['role'] == 'tool'
              ? Reply.answer('done')
              : Reply.call('task_dispatch', {
                  'title': 'read',
                  'target': 'subagent:reviewer',
                  'prompt': 'check',
                  'workspaceMode': 'inherit_readonly',
                  'wait': true,
                }),
          (_) async => true,
          orchestrator: engine.orchestrator,
          taskEnvironment: (_, _, _) => TaskEnvironment(
            workspace: relative ? p.relative(original) : original,
            model: () {
              calls++;
              return _Search(read: true);
            },
            tools: {'read_file'},
            permissionMode: 'default',
          ),
        );
        expect(Link(work.path).existsSync(), true);
        expect(engine.orchestrator!.tasks.records, isEmpty);
        expect(calls, 0);
      },
    );
  for (final stored in [true, false]) {
    test(
      'invalid arguments survive pause and a switch to a callback stored=$stored',
      () async {
        final store = SessionStore(Directory('${root.path}/store'));
        final session = stored
            ? DurableSession.stored(sessions.session(await sessions.create()))
            : DurableSession(store.create(work));
        addTearDown(session.close);
        int calls = 0;
        final tools = {
          'ping': Tool((_) => {}),
          'work': Tool((_) {
            calls++;
            return {};
          }),
        };
        final paused = await session.submit(
          'one',
          'go',
          (_, _) async => Reply.calls([
            RequestedTool('ping', {}),
            RequestedTool('work', {}, argumentsError: {'code': 'invalidJson'}),
          ]),
          (_) async => true,
          tools: tools,
          stallRepeat: 1,
        );
        expect(paused.status, 'paused');
        final next = await session.submit(
          'two',
          '',
          (_, _) async => Reply.answer('ok'),
          (_) async => true,
          tools: tools,
          resume: true,
        );
        expect(next.status, 'paused');
        expect(calls, 0);
        expect(
          (await session.read()).events.lastWhere(
            (e) => e['type'] == 'toolFinished',
          )['result']['reason'],
          'invalidArguments',
        );
      },
    );
  }
  test('child checks the admitted directory after running commit', () async {
    final engine = await HarnessEngine.stored(db, namespace: 'test');
    addTearDown(engine.close);
    final runtime = engine.orchestrator!;
    final owner = newId(), started = Completer<void>(), go = Completer<void>();
    File('${other.path}/note').writeAsStringSync('other directory');
    final scope = TaskScope(
      sessionId: owner,
      runId: newId(),
      budget: TreeBudget(),
      environment: TaskEnvironment(
        model: () => _Search(read: true),
        workspace: work.resolveSymbolicLinksSync(),
        permissionMode: 'default',
        tools: {'read_file'},
      ),
    );
    db.beforeCommit = (batch) async {
      if (batch.rows.any((r) => r['state'] == 'running') &&
          !started.isCompleted) {
        started.complete();
        await go.future;
      }
    };
    final pending = runtime.dispatchAsync(
      scope,
      TaskRequest({
        'target': 'subagent:reviewer',
        'workspaceMode': 'inherit_readonly',
        'prompt': 'read',
        'title': 'read',
      }, defaultKey: 'one'),
    );
    await started.future.timeout(const Duration(seconds: 3));
    work.renameSync('${root.path}/previous');
    Link(work.path).createSync(other.path);
    go.complete();
    final task = await pending;
    await runtime.wait(owner, {
      'taskIds': [task.id],
    }, Cancellation());
    final result = runtime.statusFor(owner, task.id);
    expect(result['output'], isNull);
    expect(result['reason'], 'workspaceChanged');
    expect(
      db.data.values.single.rows.where((e) => e['type'] == 'modelRequested'),
      isEmpty,
    );
  });
  for (final stored in [false, true]) {
    test(
      'root cannot redirect while approval or start commit waits stored=$stored',
      () async {
        final store = SessionStore(Directory('${root.path}/sessions'));
        final s = stored
            ? DurableSession.stored(
                sessions.session(await sessions.create()),
                suppliedWorkspace: work,
              )
            : DurableSession(store.create(work));
        addTearDown(s.close);
        bool moved = false;
        void move() {
          work.renameSync('${root.path}/old');
          Link(work.path).createSync(other.path);
          moved = true;
        }

        if (stored)
          db.beforeCommit = (batch) async {
            if (batch.rows.any((e) => e['type'] == 'toolStarted')) move();
          };
        await s.submit(
          'one',
          'write',
          (h, _) async => h.last['role'] == 'tool'
              ? Reply.answer('done')
              : Reply.call('write_file', {'path': 'note', 'content': 'sample'}),
          (_) async {
            if (!stored) move();
            return true;
          },
        );
        expect(moved, true);
        expect(File('${other.path}/note').existsSync(), false);
        expect(
          (await s.read()).events.singleWhere(
            (e) => e['type'] == 'toolFinished',
          )['result']['status'],
          isNot('ok'),
        );
      },
    );
    for (final changeName in [true, false]) {
      test('checkpoint identity name=$changeName stored=$stored', () async {
        final store = SessionStore(Directory('${root.path}/sessions'));
        String scrub(String s) =>
            s == (changeName ? 'workA' : 'fixture-value') ? 'workB' : s;
        final session = stored
            ? DurableSession.stored(
                sessions.session(await sessions.create()),
                redactJournal: scrub,
              )
            : DurableSession(store.create(work), redactJournal: scrub);
        addTearDown(session.close);
        var calls = 0;
        final tools = {
          'ping': Tool((_) => {}),
          for (final name in ['workA', 'workB'])
            name: Tool((_) {
              calls++;
              return {};
            }),
        };
        final first = session.submit(
          'one',
          'start',
          (_, _) async => Reply.calls([
            RequestedTool('ping', {}),
            RequestedTool('workA', {'payload': 'fixture-value'}),
          ]),
          (_) async => true,
          stallRepeat: 1,
          tools: tools,
        );
        if (changeName) {
          await expectLater(first, throwsFormatException);
        } else {
          expect((await first).status, 'paused');
          final row = (await session.read()).pause!;
          expect(
            row['checkpoint']['next']['calls'].single['argumentsRedacted'],
            true,
          );
          await session.submit(
            'two',
            '',
            (_, _) async => Reply.answer('done'),
            (_) async => true,
            resume: true,
            tools: tools,
          );
        }
        expect(calls, 0);
      });
    }
    for (final marker in [
      'runStarted',
      'toolStarted',
      'localFile',
      'toolCallId',
    ]) {
      test(
        'structural identity refuses redaction $marker stored=$stored',
        () async {
          final store = SessionStore(Directory('${root.path}/sessions'));
          String redact(String s) => s == marker ? 'masked' : s;
          final s = stored
              ? DurableSession.stored(
                  sessions.session(await sessions.create()),
                  suppliedWorkspace: work,
                  redactJournal: redact,
                )
              : DurableSession(store.create(work), redactJournal: redact);
          addTearDown(s.close);
          await expectLater(write(s), throwsFormatException);
          expect(File('${work.path}/note').existsSync(), false);
          final rows = (await s.read()).events;
          expect(
            rows.any((e) => e['type'] == 'masked' || e.containsKey('masked')),
            false,
          );
        },
      );
    }
  }
  for (final path in ['committed', 'absent', 'oldAbort', 'manual'])
    test(
      'mixed policy history resolves the grant by its own invocation path=$path',
      () async {
        final committed = path == 'committed';
        final id = await sessions.create();
        final key = (collection: 'sessions', id: id);
        final repo = sessions.session(id);
        final s = DurableSession.stored(repo, suppliedWorkspace: work);
        addTearDown(s.close);
        final files = Workspace(work);
        final docs = ExampleDocuments();
        final rules = Rules(docs, files.root, workspace: files);
        final policy = PolicyOptions(
          storedRules: rules,
          decide: (_) async => 'workspace',
        );
        if (committed) {
          failAt('approvalDecided');
        } else {
          db.beforeCommit = (batch) async {
            if (batch.rows.any((e) => e['type'] == 'workspaceGrantRequested')) {
              // The rule source exists, but the process never added the rule.
              final data = db.data[key]!;
              db.data[key] = JournalData([
                ...data.rows,
                ...batch.rows,
              ], blobs: data.blobs);
              throw StateError('lost intent response');
            }
          };
        }
        await expectLater(write(s, policy: policy), throwsStateError);
        db.beforeCommit = null;
        final rows = db.data[key]!.rows.toList();
        for (final e in rows) {
          if (e['type'] == 'workspaceGrantRequested')
            e.remove('grantWorkspace');
        }
        final unrelated = {
          'type': 'policyEvaluated',
          'sessionId': id,
          'workspace': id,
          'runId': 'old',
          'toolCallId': 'other',
          'schemaVersion': 1,
        };
        rows.insert(1, unrelated);
        rows.add({...unrelated, 'runId': rows.last['runId']});
        for (final (i, e) in rows.indexed) {
          e['sequence'] = i + 1;
        }
        db.data[key] = JournalData(rows);
        final old = PolicyOptions(
          storedRules: Rules(docs, id, workspace: files),
        );
        await expectLater(
          s.recover(policy: old),
          throwsA(isA<GrantRecoveryRequired>()),
        );
        final memory = MemoryStore.stored(ExampleDocuments(), namespace: 'app');
        final prior = await memory.bind(sessions, id);
        if (path == 'manual') {
          final intent = rows.singleWhere(
            (e) => e['type'] == 'workspaceGrantRequested',
          );
          intent
            ..remove('ruleSource')
            ..remove('grantFingerprint');
          await s.rejectLegacyGrant(
            intent['operationId'],
            policy: policy,
            reviewedRuleId: null,
          );
        } else {
          await s.recover(policy: policy);
        }
        if (path == 'oldAbort') {
          final oldRows = db.data[key]!.rows;
          oldRows
              .singleWhere((e) => e['type'] == 'workspaceGrantAborted')
              .remove('grantWorkspace');
        }
        await s.recover(policy: policy);
        if (committed) {
          expect(
            (await s.read()).events.singleWhere(
              (e) => e['type'] == 'approvalDecided',
            )['ruleId'],
            (await rules.history()).single['ruleId'],
          );
        } else {
          expect(await rules.history(), isEmpty);
          if (path != 'oldAbort')
            expect(
              (await s.read()).events.singleWhere(
                (e) =>
                    e['type'] ==
                    (path == 'manual'
                        ? 'approvalDecided'
                        : 'workspaceGrantAborted'),
              )['grantWorkspace'],
              files.root,
            );
        }
        expect(
          (await MemoryStore.stored(
            ExampleDocuments(),
            namespace: 'app',
          ).bind(sessions, id)).workspace,
          files.root,
        );
        if (prior.workspace != files.root) {
          await expectLater(
            prior.invoke(
              'memory_recall',
              {'query': 'old'},
              operation: newId(),
              policy: HarnessPolicy.hosted(old, id, files: files),
            ),
            throwsA(isA<ToolFailure>()),
          );
        }
        await s.inspectContext(10000, 100, policy);
        if (!committed) await s.cancelPaused('decline');
        final next = await s.submit(
          'after',
          'hi',
          (_, _) async => Reply.answer('ok'),
          (_) async => true,
          policy: policy,
        );
        expect(next.status, 'completed');
        final branch = await sessions.branch(
          id,
          (await s.read()).events.lastWhere(
            (e) => e['type'] == 'modelResponded',
          )['sequence'],
        );
        final child = DurableSession.stored(
          sessions.session(branch),
          suppliedWorkspace: work,
        );
        addTearDown(child.close);
        await child.inspectContext(10000, 100, policy);
        expect(File('${work.path}/note').existsSync(), isFalse);
      },
    );
  test(
    'moved file workspace cannot follow another root for inspection or writes',
    () async {
      final store = SessionStore(Directory('${root.path}/sessions'));
      final dir = store.create(work);
      final second = store.create(other);
      final b = DurableSession(second);
      addTearDown(b.close);
      await write(b);
      final rows = File('${second.path}/events.jsonl');
      final lines = rows.readAsLinesSync();
      rows.writeAsStringSync(
        '${lines.takeWhile((e) => !e.contains('"toolFinished"')).join("\n")}\n',
        flush: true,
      );
      expect((await b.read()).unresolved, hasLength(1));
      work.renameSync('${root.path}/archived');
      Link(work.path).createSync(other.path);
      final a = DurableSession(dir);
      addTearDown(a.close);
      await expectLater(
        a.inspectContext(10000, 100, null),
        throwsFormatException,
      );
      await expectLater(write(a), throwsFormatException);
      expect((await a.read()).starts, isEmpty);
    },
  );
  test('file reconciliation refuses a moved root', () async {
    final dir = SessionStore(Directory('${root.path}/sessions')).create(work);
    final a = DurableSession(dir);
    addTearDown(a.close);
    await write(a);
    final file = File('${dir.path}/events.jsonl');
    final lines = file.readAsLinesSync();
    file.writeAsStringSync(
      '${lines.takeWhile((e) => !e.contains('"toolFinished"')).join("\n")}\n',
    );
    final id = (await a.read()).unresolved.single['toolCallId'];
    work.renameSync('${root.path}/archived');
    Link(work.path).createSync(other.path);
    await expectLater(a.reconcile(id, 'resolve'), throwsFormatException);
    expect((await a.read()).unresolved, hasLength(1));
  });
  for (final legacy in [false, true]) {
    test(
      'a redactor cannot change the persisted identity legacy=$legacy',
      () async {
        final id = await sessions.create();
        final repo = sessions.session(id);
        final s = DurableSession.stored(
          repo,
          suppliedWorkspace: work,
          redactJournal: (v) => v.replaceAll('fixture-one', '[masked]'),
        );
        addTearDown(s.close);
        if (legacy) {
          final writer = await repo.open();
          writer.record({
            'type': 'toolStarted',
            'name': 'read_file',
            'toolCallId': 'read',
            'runId': 'old',
          });
          await writer.close();
          await expectLater(
            s.confirmLegacyWorkspace(sessionId: id, requestId: 'confirm'),
            throwsFormatException,
          );
        } else {
          await expectLater(write(s), throwsFormatException);
        }
        expect((await s.read()).fileRoot, isNull);
        expect(File('${work.path}/note').existsSync(), isFalse);
      },
    );
  }
  test(
    'pre-binding grant retains session rule scope and original source',
    () async {
      final id = await sessions.create();
      final key = (collection: 'sessions', id: id);
      final repo = sessions.session(id);
      final s = DurableSession.stored(repo, suppliedWorkspace: work);
      addTearDown(s.close);
      final files = Workspace(work);
      final rules = Rules(ExampleDocuments(), id, workspace: files);
      final policy = PolicyOptions(
        storedRules: rules,
        decide: (_) async => 'workspace',
      );
      // Generate the actual approval and receipt under the earlier policy scope.
      db.data[key]!.rows.first['workspace'] = id;
      failAt('approvalDecided');
      await expectLater(write(s, policy: policy), throwsStateError);
      final rows = db.data[key]!.rows.toList();
      rows.first.remove('workspace');
      for (final e in rows) {
        e.remove('fileRoot');
      }
      rows.insert(1, {
        'type': 'workspaceBound',
        'fileRoot': files.root,
        'sessionId': id,
        'schemaVersion': 1,
      });
      for (final (i, e) in rows.indexed) {
        e['sequence'] = i + 1;
      }
      db.data[key] = JournalData(rows);
      db.beforeCommit = null;
      expect((await s.read()).effectWorkspace, files.root);
      final wrong = PolicyOptions(
        storedRules: Rules(ExampleDocuments(), id, workspace: files),
      );
      await expectLater(
        s.recover(policy: wrong),
        throwsA(isA<GrantRecoveryRequired>()),
      );
      await s.recover(policy: policy);
      await s.recover(policy: policy);
      await s.inspectContext(10000, 100, policy);
      expect(
        (await s.read()).events.where((e) => e['type'] == 'approvalDecided'),
        hasLength(1),
      );
      expect(
        (await rules.history()).where((e) => e['type'] == 'ruleAdded'),
        hasLength(1),
      );
      expect(File('${work.path}/note').existsSync(), isFalse);
    },
  );
  for (final name in [
    'list_dir',
    'glob_files',
    'search_text',
    'approval',
    'checkpoint',
  ]) {
    test('legacy $name requires a confirmed original directory', () async {
      final id = await sessions.create(workspace: 'tenant');
      final repo = sessions.session(id);
      final writer = await repo.open();
      final call = {
        'name': 'write_file',
        'arguments': {'path': 'note', 'content': 'sample'},
        'toolCallId': 'write',
      };
      writer.record({
        'type': 'runStarted',
        'message': 'hello',
        'runId': 'old',
        'requestId': 'initial',
      });
      if (name == 'checkpoint') {
        writer.record({
          'type': 'runPaused',
          'runId': 'old',
          'reason': 'deadline',
          'checkpoint': {
            'next': {
              'kind': 'toolCalls',
              'calls': [call],
            },
          },
        });
      } else if (name == 'approval') {
        writer.record({'type': 'approvalRequested', 'runId': 'old', ...call});
      } else {
        writer.record({
          'type': 'toolStarted',
          'name': name,
          'toolCallId': 'read',
          'runId': 'old',
          'sideEffect': 'read',
        });
        writer.record({
          'type': 'toolFinished',
          'name': name,
          'toolCallId': 'read',
          'runId': 'old',
          'result': {'status': 'ok'},
        });
      }
      await writer.close();
      final wrong = DurableSession.stored(repo, suppliedWorkspace: other);
      final original = DurableSession.stored(repo, suppliedWorkspace: work);
      addTearDown(wrong.close);
      addTearDown(original.close);
      await expectLater(
        wrong.inspectContext(10000, 100, null),
        throwsFormatException,
      );
      await expectLater(write(wrong), throwsFormatException);
      expect(
        await original.confirmLegacyWorkspace(
          sessionId: id,
          requestId: 'confirm',
        ),
        isTrue,
      );
      await original.inspectContext(10000, 100, null);
      await expectLater(write(wrong), throwsFormatException);
      expect(File('${other.path}/note').existsSync(), isFalse);
    });
  }
  test('host write_file reconciles without a local file', () async {
    final id = await sessions.create(workspace: 'virtual');
    final repo = sessions.session(id);
    final s = DurableSession.stored(repo);
    addTearDown(s.close);
    var writes = 0;
    failAt('toolFinished');
    await expectLater(
      write(
        s,
        tools: {
          'write_file': Tool((_) {
            writes++;
            return {'ok': true};
          }),
        },
      ),
      throwsStateError,
    );
    db.beforeCommit = null;
    final reopened = DurableSession.stored(repo);
    addTearDown(reopened.close);
    final call = (await reopened.read()).unresolved.single;
    expect(
      (await reopened.reconcile(call['toolCallId'], 'checked'))['outcome'],
      'unknown',
    );
    expect((await reopened.read()).unresolved, isEmpty);
    await reopened.inspectContext(10000, 100, null);
    expect(writes, 1);
  });
}
