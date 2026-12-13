import 'dart:io';
import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleStore, ExampleDocuments;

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
