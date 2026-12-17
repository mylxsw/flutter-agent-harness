import 'dart:convert';
import 'dart:typed_data';
import 'dart:async';
import 'dart:io';
import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleStore, ExampleDocuments;

void main() {
  late Directory root, work, other;
  late ExampleStore db;
  late Sessions sessions;
  setUp(() async {
    root = Directory.systemTemp.createTempSync('workspace-claims-');
    work = Directory('${root.path}/one')..createSync();
    other = Directory('${root.path}/two')..createSync();
    db = ExampleStore();
    sessions = Sessions(db);
  });
  tearDown(() => root.deleteSync(recursive: true));
  test(
    'file start and reconciliation I/O failures preserve effect safety',
    () async {
      final dir = SessionStore(Directory('${root.path}/state')).create(work);
      final path = '${dir.resolveSymbolicLinksSync()}/events.jsonl';
      final s = DurableSession(dir);
      addTearDown(s.close);
      Future<TurnOutcome> send() => s.submit(
        newId(),
        'file',
        (_, _) async =>
            Reply.call('write_file', {'path': 'note', 'content': 'fixture'}),
        (_) async => true,
      );
      Future<void> fail(String event, Future<Object> Function() action) =>
          expectLater(
            IOOverrides.runWithIOOverrides(action, _Faults(path, event)),
            throwsA(isA<FileSystemException>()),
          );
      await fail('toolStarted', send);
      expect(File('${work.path}/note').existsSync(), isFalse);
      await s.recover();
      await fail('toolFinished', send);
      expect(File('${work.path}/note').readAsStringSync(), 'fixture');
      final call = (await s.read()).unresolved.single['toolCallId'] as String;
      await fail('toolReconciled', () => s.reconcile(call, 'receipt'));
      expect((await s.read()).unresolved, hasLength(1));
      expect((await s.reconcile(call, 'receipt'))['outcome'], 'applied');
    },
  );
  test('invalid resume and policy failure cannot bind a coding root', () async {
    final id = await sessions.create(workspace: 'tenant');
    DurableSession open(Directory root) =>
        DurableSession.stored(sessions.session(id), suppliedWorkspace: root);
    final wrong = open(other), valid = open(work);
    addTearDown(wrong.close);
    addTearDown(valid.close);
    Future<TurnOutcome> send(
      DurableSession s, {
      bool resume = false,
      PolicyOptions? policy,
    }) => s.submit(
      newId(),
      'hello',
      (_, _) async => Reply.answer('ok'),
      (_) async => false,
      resume: resume,
      policy: policy,
    );
    await expectLater(send(wrong, resume: true), throwsStateError);
    await expectLater(
      send(
        wrong,
        policy: PolicyOptions(
          storedRules: Rules(ExampleDocuments(), 'another'),
        ),
      ),
      throwsStateError,
    );
    expect(
      (await wrong.read()).events.where((e) => e.containsKey('fileRoot')),
      isEmpty,
    );
    expect((await send(valid)).status, 'completed');
    await expectLater(send(wrong), throwsFormatException);
  });
  for (final stored in [false, true]) {
    test(
      'host gate must match physical and logical scope stored=$stored',
      () async {
        final scope = stored ? 'tenant' : work.resolveSymbolicLinksSync();
        final s = stored
            ? DurableSession.stored(
                sessions.session(await sessions.create(workspace: scope)),
                suppliedWorkspace: work,
              )
            : DurableSession(
                SessionStore(Directory('${root.path}/state')).create(work),
              );
        addTearDown(s.close);
        for (final (logical, dir) in [('tenant', other), ('wrong', work)]) {
          final gate = HarnessPolicy.hosted(
            PolicyOptions(),
            logical,
            files: Workspace(dir),
          );
          await expectLater(
            s.inspectContext(10000, 100, null, hostPolicy: gate),
            throwsArgumentError,
          );
          await expectLater(
            s.submit(
              newId(),
              'hello',
              (_, _) async => Reply.answer('wrong'),
              (_) async => true,
              hostPolicy: gate,
            ),
            throwsArgumentError,
          );
        }
        final valid = HarnessPolicy.hosted(
          PolicyOptions(),
          scope,
          files: Workspace(work),
        );
        await s.inspectContext(10000, 100, null, hostPolicy: valid);
        expect(
          (await s.submit(
            newId(),
            'hello',
            (_, _) async => Reply.answer('ok'),
            (_) async => true,
            hostPolicy: valid,
          )).status,
          'completed',
        );
      },
    );
  }
  test(
    'old unresolved file write requires explicit binding before reconciliation',
    () async {
      final id = await sessions.create(workspace: 'legacy');
      final key = (collection: 'sessions', id: id);
      final repo = sessions.session(id);
      final old = DurableSession.stored(repo, suppliedWorkspace: work);
      final missing = DurableSession.stored(repo);
      addTearDown(old.close);
      addTearDown(missing.close);
      db.beforeCommit = (batch) async {
        if (batch.rows.any((e) => e['type'] == 'toolFinished'))
          throw StateError('lost finish');
      };
      await expectLater(
        old.submit(
          'write',
          'note',
          (_, _) async =>
              Reply.call('write_file', {'path': 'note', 'content': 'fixture'}),
          (_) async => true,
        ),
        throwsStateError,
      );
      final rows = db.data[key]!.rows
          .where((e) => e['type'] != 'workspaceBound')
          .toList();
      for (final (i, e) in rows.indexed) {
        e.remove('fileRoot');
        e['sequence'] = i + 1;
      }
      db.data[key] = JournalData(rows);
      db.beforeCommit = null;
      final call =
          (await missing.read()).unresolved.single['toolCallId'] as String;
      await expectLater(missing.reconcile(call, 'unsafe'), throwsStateError);
      await expectLater(
        old.reconcile(call, 'unconfirmed'),
        throwsFormatException,
      );
      expect((await old.read()).unresolved, hasLength(1));
      await expectLater(
        old.confirmLegacyWorkspace(sessionId: 'not-this', requestId: 'bind'),
        throwsStateError,
      );
      expect(
        await old.confirmLegacyWorkspace(sessionId: id, requestId: 'bind'),
        isTrue,
      );
      expect(
        await old.confirmLegacyWorkspace(sessionId: id, requestId: 'bind'),
        isFalse,
      );
      db.beforeCommit = (batch) async => throw StateError('lost reconcile');
      await expectLater(old.reconcile(call, 'verify'), throwsStateError);
      expect((await missing.read()).unresolved, hasLength(1));
      db.beforeCommit = null;
      expect((await old.reconcile(call, 'verify'))['outcome'], 'applied');
      expect((await missing.read()).unresolved, isEmpty);
    },
  );
  for (final mode in [
    'file',
    'repository',
    'inferred',
    'logical',
    'physical',
  ]) {
    final stored = mode == 'logical' || mode == 'physical';
    test('late writer must atomically claim the workspace mode=$mode', () async {
      final files = SessionStore(Directory('${root.path}/store'));
      Future<DurableSession> open() async => stored
          ? DurableSession.stored(
              sessions.session(
                await sessions.create(
                  workspace: mode == 'logical' ? 'tenant' : null,
                ),
              ),
              suppliedWorkspace: mode == 'logical' ? null : work,
            )
          : mode == 'repository'
          ? DurableSession.stored(FileSessionRepository(files.create(work)))
          : DurableSession(
              files.create(work),
              store: mode == 'file' ? files : null,
            );
      final a = await open(), b = await open();
      addTearDown(a.close);
      addTearDown(b.close);
      var count = 0;
      final ready = Completer<void>(), go = Completer<void>();
      Future<TurnOutcome> send(DurableSession session, bool hold) =>
          session.submit(
            newId(),
            'write',
            (h, _) async {
              if (h.last['role'] == 'tool') return Reply.answer('ok');
              if (hold && !stored) {
                ready.complete();
                await go.future;
              }
              return Reply.call('post', {});
            },
            (_) async => true,
            tools: {
              'post': Tool((_) {
                count++;
                return {'ok': true};
              }, diff: (_) => 'change'),
            },
          );
      var first = true;
      db.beforeCommit = (batch) async {
        if (first && batch.rows.any((row) => row['type'] == 'toolStarted')) {
          first = false;
          ready.complete();
          await go.future;
        }
        if (batch.rows.any((row) => row['type'] == 'toolFinished'))
          throw StateError('lost result');
      };
      final late = send(b, true);
      await ready.future;
      if (stored) {
        await expectLater(send(a, false), throwsStateError);
      } else {
        await send(a, false);
        final file = File(
          '${(a.repository as FileSessionRepository).directory.path}/events.jsonl',
        );
        final lines = file.readAsLinesSync().takeWhile(
          (s) => !s.contains('"type":"toolFinished"'),
        );
        file.writeAsStringSync('${lines.join("\n")}\n', flush: true);
      }
      expect((await a.read()).unresolved, hasLength(1));
      db.beforeCommit = null;
      go.complete();
      final conflict = stored
          ? isA<WorkspaceEffectConflict>()
          : isA<UnknownEffect>();
      await expectLater(late, throwsA(conflict));
      expect(count, 1);
      expect((await b.read()).unresolved, isEmpty);
      await expectLater(send(b, false), throwsA(conflict));
      expect(count, 1);
    });
  }
  for (final logical in [true, false]) {
    test(
      'coding roots bind independently of logical scope logical=$logical',
      () async {
        final scope = logical ? 'tenant' : work.resolveSymbolicLinksSync();
        final id = await sessions.create(workspace: scope);
        DurableSession open(Directory root) => DurableSession.stored(
          sessions.session(id),
          suppliedWorkspace: root,
        );
        final wrong = open(other);
        final valid = open(work);
        addTearDown(wrong.close);
        addTearDown(valid.close);
        if (!logical)
          await expectLater(
            wrong.inspectContext(10000, 100, null),
            throwsFormatException,
          );
        final options = PolicyOptions();
        final result = await valid.submit(
          'valid',
          'hello',
          (_, _) async => Reply.answer('ok'),
          (_) async => false,
          policy: options,
        );
        expect(result.status, 'completed');
        await valid.inspectContext(10000, 100, options);
        await expectLater(
          wrong.inspectContext(10000, 100, options),
          throwsFormatException,
        );
        await expectLater(
          wrong.submit(
            'bad',
            'bad',
            (_, _) async => Reply.answer('bad'),
            (_) async => false,
          ),
          throwsFormatException,
        );
        db.beforeCommit = (batch) async {
          if (batch.rows.any((row) => row['type'] == 'toolFinished'))
            throw StateError('lost reply');
        };
        await expectLater(
          valid.submit(
            'write',
            'note',
            (_, _) async => Reply.call('write_file', {
              'path': 'note',
              'content': 'fixture',
            }),
            (_) async => true,
          ),
          throwsStateError,
        );
        db.beforeCommit = null;
        final call = (await valid.read()).unresolved.single;
        await expectLater(
          wrong.reconcile(call['toolCallId'], 'bad'),
          throwsFormatException,
        );
        expect((await valid.read()).unresolved, hasLength(1));
        await valid.reconcile(call['toolCallId'], 'good');
        expect((await valid.read()).unresolved, isEmpty);
      },
    );
  }
}

final class _Faults extends IOOverrides {
  _Faults(this.path, this.event);
  final String path, event;
  @override
  File createFile(String name) {
    final file = super.createFile(name);
    return name == path ? _JournalFile(file, event) : file;
  }
}

class _JournalFile implements File {
  _JournalFile(this.delegate, this.event);
  final File delegate;
  final String event;
  @override
  Uint8List readAsBytesSync() => delegate.readAsBytesSync();
  @override
  RandomAccessFile openSync({FileMode mode = FileMode.read}) =>
      _FailWrite(delegate.openSync(mode: mode), event);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FailWrite implements RandomAccessFile {
  _FailWrite(this.file, this.event);
  final RandomAccessFile file;
  final String event;
  @override
  void writeStringSync(String string, {Encoding encoding = utf8}) {
    if (string.contains('"type":"$event"'))
      throw FileSystemException('injected $event');
    file.writeStringSync(string, encoding: encoding);
  }

  @override
  void flushSync() => file.flushSync();
  @override
  void closeSync() => file.closeSync();
  @override
  Uint8List readSync(int count) => file.readSync(count);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
