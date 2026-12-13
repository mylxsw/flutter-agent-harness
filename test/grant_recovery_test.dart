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
  Future<TurnOutcome> submit(
    DurableSession target,
    PolicyOptions policy, {
    void Function(Json)? observe,
  }) => target.submit(
    newId(),
    'create',
    (history, _) async => history.last['role'] == 'tool'
        ? Reply.answer('done')
        : Reply.call('write_file', {'path': 'a.txt', 'content': 'value'}),
    (_) async => true,
    policy: policy,
    onEvent: observe,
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

  for (final mode in ['deny', 'revoke', 'process']) {
    test('synchronous file observer invalidates authority via $mode', () async {
      final store = SessionStore(Directory('${root.path}/sessions'));
      final target = DurableSession(
        store.create(Directory(files.root)),
        store: store,
      );
      addTearDown(target.close);
      final fileRules = RuleStore(home, files.root);
      final grant = fileRules.add(allow, 'before');
      var reached = 0;
      await submit(
        target,
        PolicyOptions(policyHome: home),
        observe: (row) {
          if (row['type'] != 'toolStarted') return;
          reached++;
          if (mode == 'deny') {
            fileRules.add({
              'effect': 'deny',
              'scope': {'kind': 'any'},
            }, 'denied');
          } else if (mode == 'revoke') {
            fileRules.revoke(grant['ruleId'], 'undo');
          } else {
            final script = File('${root.path}/undo.dart')
              ..writeAsStringSync('''
import 'dart:io';
import 'package:flutter_agent_harness/harness.dart';
void main(List<String> args) {
  RuleStore(Directory(args[0]),args[1]).revoke(args[2],'undo');
}
''');
            final result = Process.runSync(Platform.resolvedExecutable, [
              '--packages=${Directory.current.path}/.dart_tool/package_config.json',
              script.path,
              home.path,
              files.root,
              grant['ruleId'] as String,
            ]);
            expect(result.exitCode, 0, reason: result.stderr.toString());
          }
        },
      );
      expect(reached, 1);
      expect(
        target.transcript.events.singleWhere(
          (e) => e['type'] == 'toolFinished',
        )['result'],
        containsPair('executed', false),
      );
      expect(target.transcript.unresolved, isEmpty);
      expect(File('${files.root}/a.txt').existsSync(), false);
    });
  }

  test(
    'only replace rules for file submission, inspection and grant recovery',
    () async {
      final store = SessionStore(Directory('${root.path}/sessions'));
      final dir = store.create(Directory(files.root));
      final target = DurableSession(dir, store: store);
      expect(
        (await target.inspectContext(128000, 8192, options))['action'],
        'send',
      );
      expect((await submit(target, options)).status, 'completed');
      await target.close();
      final file = File('${dir.path}/events.jsonl');
      final prefix = file
          .readAsLinesSync()
          .takeWhile((line) => jsonDecode(line)['type'] != 'approvalDecided')
          .toList();
      expect(jsonDecode(prefix.last)['type'], 'workspaceGrantRequested');
      expect(jsonDecode(prefix.last)['ruleSource'], await rules.identity());
      file.writeAsStringSync('${prefix.join("\n")}\n', flush: true);
      final reopened = DurableSession(dir, store: store);
      addTearDown(reopened.close);
      await expectLater(
        reopened.recover(),
        throwsA(isA<GrantRecoveryRequired>()),
      );
      expect(await reopened.recover(policy: options), isTrue);
      expect(await reopened.recover(policy: options), isFalse);
      final grant = (await rules.history()).single;
      final decision = reopened.transcript.events.singleWhere(
        (row) => row['type'] == 'approvalDecided',
      );
      expect(decision['ruleId'], grant['ruleId']);
      expect(decision['approved'], isTrue);
      expect(
        (await reopened.inspectContext(128000, 8192, options))['action'],
        'send',
      );
      expect(Directory('${store.directory.path}/policy').existsSync(), isFalse);
    },
  );

  test('file recovery converges after truncating each repair row', () async {
    final store = SessionStore(Directory('${root.path}/sessions'));
    final dir = store.create(Directory(files.root));
    final target = DurableSession(dir, store: store);
    addTearDown(target.close);
    await submit(target, PolicyOptions(decide: (_) async => 'workspace'));
    final file = File('${dir.path}/events.jsonl');
    void truncate(Iterable<String> lines) =>
        file.writeAsStringSync('${lines.join('\n')}\n', flush: true);
    truncate(
      file.readAsLinesSync().takeWhile(
        (line) => jsonDecode(line)['type'] != 'approvalDecided',
      ),
    );
    final writer = await target.repository.open();
    try {
      for (final row in Transcript.fold(writer.rows).recoveryRecords()) {
        writer.record(row);
      }
    } finally {
      await writer.close();
    }
    expect(target.transcript.pause?['reason'], 'awaitingApproval');
    final prefix = file.readAsLinesSync().length;
    await target.recover();
    final repaired = file.readAsLinesSync();
    expect(repaired.skip(prefix).map((line) => jsonDecode(line)['type']), [
      'approvalDecided',
      'runResumed',
      'toolFinished',
      'runFinished',
    ]);
    for (var i = prefix; i <= repaired.length; i++) {
      truncate(repaired.take(i));
      final reopened = DurableSession(dir, store: store);
      try {
        await reopened.recover();
        expect(await reopened.recover(), false);
        expect(reopened.transcript.pause, isNull);
        expect(reopened.transcript.interrupted, isEmpty);
        expect(file.readAsLinesSync().length, repaired.length);
        expect(
          reopened.transcript.events.where((e) => e['type'] == 'toolStarted'),
          isEmpty,
        );
      } finally {
        await reopened.close();
      }
    }
  });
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

  for (final siblings in [false, true]) {
    test(
      'manual denial survives file restart at a deadline, siblings=$siblings',
      () async {
        final store = SessionStore(Directory('${root.path}/sessions'));
        final dir = store.create(Directory(files.root));
        final target = DurableSession(dir, store: store);
        final writer = await target.repository.open();
        const call = {
          'toolCallId': 'one',
          'name': 'write_file',
          'arguments': {'path': 'a.txt', 'content': 'never'},
        };
        final pending = [
          call,
          if (siblings)
            {
              'toolCallId': 'two',
              'name': 'write_file',
              'arguments': {'path': 'b.txt', 'content': 'allowed'},
            },
        ];
        try {
          writer.record({
            'type': 'runStarted',
            'message': 'old',
            'runId': 'run',
          });
          for (final type in [
            'toolProposed',
            'approvalRequested',
            'workspaceGrantRequested',
          ]) {
            writer.record({
              ...call,
              'type': type,
              'runId': 'run',
              if (type == 'workspaceGrantRequested') 'operationId': 'old',
            });
          }
          writer.record({
            'type': 'runPaused',
            'reason': 'deadline',
            'runId': 'run',
            'checkpoint': {
              'next': {
                'kind': 'toolCalls',
                'calls': pending,
                'toolCallIds': pending.map((c) => c['toolCallId']).toList(),
              },
            },
          });
        } finally {
          await writer.close();
        }
        final policy = PolicyOptions(permissionMode: 'acceptEdits');
        final file = File('${dir.path}/events.jsonl');
        final original = file.readAsLinesSync();
        await target.cancelPaused('original-cancel');
        final cancelled = file.readAsLinesSync();
        for (
          var count = original.length + 1;
          count <= cancelled.length;
          count++
        ) {
          file.writeAsStringSync(
            '${cancelled.take(count).join("\n")}\n',
            flush: true,
          );
          final rejecting = DurableSession(dir, store: store);
          expect(
            await rejecting.rejectLegacyGrant(
              'old',
              policy: policy,
              reviewedRuleId: null,
            ),
            isTrue,
          );
          await rejecting.close();
          final repairs = file.readAsLinesSync();
          // Crash again after any committed repair, including just the decision.
          for (var n = count + 1; n <= repairs.length; n++) {
            file.writeAsStringSync(
              '${repairs.take(n).join("\n")}\n',
              flush: true,
            );
            final resumed = DurableSession(dir, store: store);
            try {
              await resumed.recover();
              expect(await resumed.recover(), isFalse);
              await expectLater(
                resumed.submit(
                  'resume',
                  '',
                  (_, _) async => Reply.answer('wrong'),
                  (_) async => true,
                  resume: true,
                  policy: policy,
                ),
                throwsStateError,
              );
              final state = resumed.transcript;
              expect(state.pause, isNull);
              expect(state.finishes['run']?['requestId'], 'original-cancel');
              expect(state.finishes['run']?['status'], 'cancelled');
              expect(
                state.events.where((e) => e['type'] == 'toolFinished'),
                hasLength(pending.length),
              );
              expect(
                state.calls.values.map((e) => e['result']['status']),
                everyElement('cancelled'),
              );
              for (final name in ['a.txt', 'b.txt'])
                expect(File('${files.root}/$name').existsSync(), isFalse);
            } finally {
              await resumed.close();
            }
          }
        }
        file.writeAsStringSync('${original.join("\n")}\n', flush: true);
        expect(
          await target.rejectLegacyGrant(
            'old',
            policy: policy,
            reviewedRuleId: null,
          ),
          true,
        );
        await target.close();
        final lines = file.readAsLinesSync();
        for (var n = lines.length - 2; n <= lines.length; n++) {
          file.writeAsStringSync('${lines.take(n).join('\n')}\n', flush: true);
          final reopened = DurableSession(dir, store: store);
          try {
            await reopened.recover();
            expect(await reopened.recover(), false);
            expect(
              await reopened.rejectLegacyGrant(
                'old',
                policy: policy,
                reviewedRuleId: null,
              ),
              false,
            );
            final state = reopened.transcript;
            expect(state.calls['one']?['result']?['status'], 'denied');
            if (siblings) {
              expect(state.pause?['checkpoint']['next']['toolCallIds'], [
                'two',
              ]);
              if (n == lines.length) {
                await reopened.submit(
                  'resume',
                  '',
                  (_, _) async => Reply.answer('done'),
                  (_) async => true,
                  resume: true,
                  policy: policy,
                  deadline: DateTime.now().add(const Duration(minutes: 1)),
                );
                expect(
                  File('${files.root}/b.txt').readAsStringSync(),
                  'allowed',
                );
              }
            } else {
              expect(state.pause, isNull);
              await expectLater(
                reopened.submit(
                  'resume',
                  '',
                  (_, _) async => Reply.answer('done'),
                  (_) async => true,
                  resume: true,
                  policy: policy,
                ),
                throwsStateError,
              );
            }
            expect(File('${files.root}/a.txt').existsSync(), false);
          } finally {
            await reopened.close();
          }
        }
      },
    );
  }
  test('intermediate unbound approval requires reviewed rejection', () async {
    await interrupted();
    final intent = (await session.read()).events.singleWhere(
      (r) => r['type'] == 'workspaceGrantRequested',
    );
    final op = intent['operationId'] as String;
    final original = (await rules.list()).single['ruleId'] as String;
    final key = db.data.keys.single;
    final snapshot = db.data[key]!;
    db.data[key] = JournalData([
      for (final row in snapshot.rows)
        if (row['type'] == 'workspaceGrantRequested')
          ({...row}
            ..remove('ruleSource')
            ..remove('grantFingerprint'))
        else
          row,
    ], blobs: snapshot.blobs);
    await expectLater(
      session.recover(policy: options),
      throwsA(
        isA<GrantRecoveryRequired>().having(
          (e) => e.unboundOperation,
          'operation',
          op,
        ),
      ),
    );
    Future<bool> reject(String? id) =>
        session.rejectLegacyGrant(op, policy: options, reviewedRuleId: id);
    await expectLater(reject(null), throwsFormatException);
    await expectLater(reject(original), throwsStateError);
    await rules.revoke(original, 'reviewed');
    expect(await reject(original), true);
    expect(await reject(original), false);
    await session.recover(policy: options);
    final state = await session.read();
    expect(
      state.events.singleWhere(
        (e) => e['type'] == 'approvalDecided',
      )['approved'],
      false,
    );
    expect(state.events.where((e) => e['type'] == 'toolStarted'), isEmpty);
    expect(state.pause, isNull);
    expect(await rules.list(), isEmpty);
  });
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
