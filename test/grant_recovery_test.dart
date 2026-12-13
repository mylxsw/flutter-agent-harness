import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleDocuments, ExampleStore;

const allow = <String, dynamic>{
  'effect': 'allow',
  'role': 'coding',
  'tool': 'write_file',
  'toolMajor': 1,
  'scope': <String, dynamic>{'kind': 'path', 'path': 'a.txt', 'match': 'exact'},
};
Future<String> _write(String root, String home, int i, {String? id}) =>
    Isolate.run(() {
      final store = RuleStore(Directory(home), root);
      if (id != null) return store.revoke(id, 'revoke-$i')['ruleId'] as String;
      return store.add({
            'effect': 'deny',
            'role': 'role-$i',
            'scope': {'kind': 'any'},
          }, 'add-$i')['ruleId']
          as String;
    });

void main() {
  late Directory root, home;
  late Workspace files;
  late Sessions sessions;
  late ExampleStore db;
  late ExampleDocuments docs;
  late Rules rules;
  late DurableSession session;
  late PolicyOptions options;
  setUp(() async {
    root = Directory.systemTemp.createTempSync();
    addTearDown(() => root.deleteSync(recursive: true));
    home = Directory('${root.path}/policy');
    files = Workspace(Directory('${root.path}/work')..createSync());
    docs = ExampleDocuments();
    db = ExampleStore();
    rules = Rules(docs, files.root, workspace: files);
    options = PolicyOptions(
      storedRules: rules,
      decide: (_) async => 'workspace',
    );
    sessions = Sessions(db);
    session = DurableSession.stored(
      sessions.session(await sessions.create(workspace: files.root)),
      suppliedWorkspace: Directory(files.root),
    );
    addTearDown(session.close);
  });
  Future<TurnOutcome> submit(DurableSession target, PolicyOptions policy) =>
      target.submit(
        newId(),
        'create',
        (history, _) async => history.last['role'] == 'tool'
            ? Reply.answer('done')
            : Reply.call('write_file', {'path': 'a.txt', 'content': 'value'}),
        (_) async => true,
        policy: policy,
      );
  for (final mode in ['deny', 'revoke']) {
    test('final authority rejects $mode while toolStarted commits', () async {
      final grant = await rules.add(allow, 'approved');
      final entered = Completer<void>(), release = Completer<void>();
      db.beforeCommit = (batch) async {
        if (batch.rows.any((e) => e['type'] == 'toolStarted')) {
          entered.complete();
          await release.future;
        }
      };
      final run = submit(session, options);
      await entered.future;
      if (mode == 'deny') {
        await rules.add({
          'effect': 'deny',
          'scope': {'kind': 'any'},
        }, 'deny');
      } else {
        await rules.revoke(grant['ruleId'], 'undo');
      }
      release.complete();
      await run;
      final history = await session.read();
      expect(history.unresolved, isEmpty);
      expect(
        history.events.singleWhere(
          (e) => e['type'] == 'toolFinished',
        )['result'],
        containsPair('executed', false),
      );
      expect(File('${files.root}/a.txt').existsSync(), false);
    });
  }
  Future<void> interrupted({bool duplicate = false}) async {
    db.beforeCommit = (batch) async {
      if (duplicate &&
          batch.rows.any((e) => e['type'] == 'workspaceGrantRequested'))
        await rules.add(allow, 'another');
      if (batch.rows.any((e) => e['type'] == 'approvalDecided'))
        throw StateError('interrupted');
    };
    await expectLater(submit(session, options), throwsStateError);
    db.beforeCommit = null;
  }

  for (final duplicate in [false, true]) {
    test(
      'missing and wrong source do not change state, duplicate=$duplicate',
      () async {
        await interrupted(duplicate: duplicate);
        final before = (await session.read()).events;
        await expectLater(
          session.recover(),
          throwsA(isA<GrantRecoveryRequired>()),
        );
        final other = Rules(ExampleDocuments(), files.root, workspace: files);
        await other.identity(create: true);
        await expectLater(
          session.recover(policy: PolicyOptions(storedRules: other)),
          throwsA(isA<GrantRecoveryRequired>()),
        );
        expect((await session.read()).events, before);
        final data = docs.values[rules.key]!;
        for (final field in [
          'role',
          'tool',
          'scope',
          'effect',
          'sessionId',
          'toolCallId',
          'toolMajor',
        ]) {
          final value = jsonDecode(data);
          final rows = value['rows'] as List;
          final row = ['sessionId', 'toolCallId'].contains(field)
              ? rows.last
              : rows.first;
          row[field] = switch (field) {
            'effect' => 'deny',
            'toolMajor' => 2,
            'scope' => {...allow['scope'], 'path': 'other.txt'},
            _ => 'other',
          };
          docs.values[rules.key] = jsonEncode(value);
          await expectLater(
            session.recover(policy: options),
            throwsFormatException,
          );
          expect((await session.read()).events, before);
        }
        docs.values[rules.key] = data;
        expect(await session.recover(policy: options), true);
        final recovered = await session.read();
        expect(recovered.pause, isNull);
        expect(
          recovered.events.singleWhere(
            (e) => e['type'] == 'approvalDecided',
          )['ruleId'],
          (await rules.list()).single['ruleId'],
        );
        expect(await session.recover(), false);
      },
    );
  }
  test('reconciliation clears a previous spurious approval pause', () async {
    await interrupted();
    final writer = await session.repository.open();
    for (final e in Transcript.fold(writer.rows).recoveryRecords())
      writer.record(e);
    await writer.close();
    expect((await session.read()).pause?['reason'], 'awaitingApproval');
    await session.recover(policy: options);
    expect((await session.read()).pause, isNull);
    expect((await session.read()).interrupted, isEmpty);
  });
  test(
    'custom rule home never falls back to the default on recovery',
    () async {
      final store = SessionStore(Directory('${root.path}/sessions'));
      final dir = store.create(Directory(files.root));
      final fileSession = DurableSession(dir, store: store);
      addTearDown(fileSession.close);
      final original = PolicyOptions(
        policyHome: home,
        decide: (_) async => 'workspace',
      );
      await submit(fileSession, original);
      final file = File('${dir.path}/events.jsonl');
      final log = file
          .readAsLinesSync()
          .takeWhile((s) => jsonDecode(s)['type'] != 'approvalDecided')
          .join('\n');
      file.writeAsStringSync('$log\n', flush: true);
      await expectLater(
        fileSession.recover(),
        throwsA(isA<GrantRecoveryRequired>()),
      );
      expect(file.readAsStringSync(), '$log\n');
      await fileSession.recover(policy: original);
      expect(fileSession.transcript.pause, isNull);
      expect(
        fileSession.transcript.events.singleWhere(
          (e) => e['type'] == 'approvalDecided',
        )['recovered'],
        true,
      );
    },
  );
  test(
    'legacy rule file remains readable after duplicate receipts and concurrent writers',
    () async {
      RuleStore reopen() => RuleStore(home, files.root);
      final file = reopen().file..createSync(recursive: true);
      final old = {
        'sequence': 1,
        'type': 'ruleAdded',
        'requestId': 'old',
        'ruleId': newId(),
        'workspace': files.root,
        ...allow,
      };
      file.writeAsStringSync('${jsonEncode(old)}\n');
      final before = file.readAsBytesSync();
      expect(reopen().add(allow, 'second')['duplicate'], true);
      expect(file.readAsBytesSync(), before);
      reopen().revoke(old['ruleId'], 'undo');
      expect(reopen().add(allow, 'second')['duplicate'], true);
      expect(reopen().list(), isEmpty);
      final ids = await Future.wait(
        List.generate(8, (i) => _write(files.root, home.path, i)),
      );
      expect(reopen().list(), hasLength(8));
      await Future.wait(
        List.generate(
          ids.length,
          (i) => _write(files.root, home.path, i, id: ids[i]),
        ),
      );
      expect(reopen().list(), isEmpty);
      expect(
        reopen().history().map((r) => r['type']),
        everyElement(isIn(['ruleAdded', 'ruleRevoked'])),
      );
      expect(reopen().history(), hasLength(18));
    },
    skip: Platform.isMacOS || Platform.isLinux
        ? false
        : 'POSIX descriptor locking',
  );
}
