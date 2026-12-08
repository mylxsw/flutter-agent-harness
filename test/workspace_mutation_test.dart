import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/durable.dart';
import 'package:flutter_agent_harness/policy_host.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/sandbox.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:flutter_agent_harness/workspace.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory work, session;
  late File file;
  setUp(() {
    final root = Directory.systemTemp.createTempSync('harness-mutation-');
    addTearDown(() => root.deleteSync(recursive: true));
    work = Directory(p.join(root.path, 'work'))..createSync();
    file = File(p.join(work.path, 'note.txt'))
      ..writeAsStringSync('before\nheading \t\nbody\n');
    session = SessionStore(Directory(p.join(root.path, 'store'))).create(work);
  });
  const edit = {
    'path': 'note.txt',
    'oldText': 'heading\nbody',
    'newText': 'title\nbody',
  };
  Future<TurnOutcome> call(
    String request,
    String tool,
    Json args, {
    Future<String> Function(Json)? decide,
    String permissionMode = 'default',
    SandboxVerification? sandbox,
  }) => DurableSession(session).submit(
    request,
    tool,
    (history, schemas) async {
      final user = history.lastIndexWhere(
        (message) => message['role'] == 'user',
      );
      return history.length == user + 1
          ? Reply.call(tool, args)
          : Reply.answer('finished');
    },
    (_) async => false,
    policy: PolicyOptions(
      permissionMode: permissionMode,
      sandbox: sandbox,
      decide: decide,
    ),
  );

  test(
    'the recorded read supplies the canonical version across turns',
    () async {
      expect((await call('edit-without-read', 'edit_file', edit)).code, 1);
      expect((await call('read', 'read_file', {'path': './note.txt'})).code, 0);
      final original = file.readAsStringSync();
      file.writeAsStringSync('External rewrite\n');
      expect(
        (await call(
          'conflict',
          'edit_file',
          edit,
          decide: (_) async {
            fail('a stale change must be rejected before approval');
          },
        )).code,
        4,
      );
      expect(file.readAsStringSync(), 'External rewrite\n');
      file.writeAsStringSync(original);
      expect(
        (await call(
          'approved',
          'edit_file',
          edit,
          decide: (request) async {
            expect(request['diff'], contains('+title'));
            expect(request['arguments']['expectedVersion'], isNotEmpty);
            return 'once';
          },
        )).code,
        0,
      );
      expect(file.readAsStringSync(), 'before\ntitle\nbody\n');
    },
  );

  test(
    'fuzzy failures include nearby line numbers and never replace multiple matches',
    () {
      final tools = Workspace(work).tools(writable: true);
      file.writeAsStringSync('heading \nbody\n\nheading\t\nbody\n');
      tools['read_file']!.execute({'path': 'note.txt'});
      final mutate = tools['edit_file']!.execute;
      expect(
        () => mutate({...edit, 'replaceAll': true}),
        throwsA(
          isA<ToolFailure>()
              .having((e) => e.reason, 'reason', 'ambiguousMatch')
              .having(
                (e) => (e.details['nearby'] as List).map((row) => row['line']),
                'lines',
                containsAll([1, 4]),
              ),
        ),
      );
      expect(
        () => mutate({...edit, 'oldText': 'heading and more'}),
        throwsA(
          isA<ToolFailure>()
              .having((e) => e.reason, 'reason', 'noMatch')
              .having(
                (e) => e.details['nearby'][0]['text'],
                'snippet',
                'heading ',
              ),
        ),
      );
      expect(file.readAsStringSync(), 'heading \nbody\n\nheading\t\nbody\n');
    },
  );

  test(
    'delete previews the path, honors denial and revalidates after approval',
    () async {
      const path = {'path': 'note.txt'};
      expect((await call('read', 'read_file', path)).code, 0);
      expect(
        (await call(
          'deny',
          'delete_file',
          path,
          decide: (request) async {
            expect(request['diff'], contains('--- a/note.txt\n+++ /dev/null'));
            expect(request['resource']['path'], 'note.txt');
            return 'deny';
          },
        )).code,
        2,
      );
      expect(file.existsSync(), true);
      expect(
        (await call(
          'stale',
          'delete_file',
          path,
          decide: (_) async {
            file.writeAsStringSync('Do not delete this rewrite.');
            return 'once';
          },
        )).code,
        4,
      );
      expect(file.readAsStringSync(), 'Do not delete this rewrite.');
      expect((await call('read-again', 'read_file', path)).code, 0);
      expect(
        (await call(
          'delete',
          'delete_file',
          path,
          decide: (_) async => 'once',
        )).code,
        0,
      );
      expect(file.existsSync(), false);
    },
  );

  for (final (label, permissionMode, verified, verdict, reason) in [
    ('verified acceptEdits', 'acceptEdits', true, 'allow', 'modeDefault'),
    (
      'disabled sandbox with acceptEdits',
      'acceptEdits',
      false,
      'allow',
      'modeDefault',
    ),
    ('verified default', 'default', true, 'ask', 'modeDefault'),
  ]) {
    test('delete applies workspace-write policy in $label', () async {
      const path = {'path': 'note.txt'};
      final workspace = Workspace(work);
      final sandbox = SandboxVerification.detect(
        SandboxPolicy(workspace.root, enabled: verified),
      );
      expect(sandbox.verified, verified);
      if (verified) expect(sandbox.backend.mechanism, 'seatbelt');
      expect((await call('read', 'read_file', path)).code, 0);

      final outside = file.copySync(p.join(work.parent.path, 'outside.txt'));
      final original = outside.readAsStringSync();
      Future<String> unexpectedApproval(Json _) async =>
          fail('an invalid deletion must fail before approval');
      final escaped = await call(
        'escape',
        'delete_file',
        {
          'path': '../outside.txt',
          'expectedVersion': workspace.observe('note.txt'),
        },
        permissionMode: permissionMode,
        sandbox: sandbox,
        decide: unexpectedApproval,
      );
      expect(escaped.code, 1);
      expect(outside.readAsStringSync(), original);

      file.writeAsStringSync('New version');
      final stale = await call(
        'stale',
        'delete_file',
        path,
        permissionMode: permissionMode,
        sandbox: sandbox,
        decide: unexpectedApproval,
      );
      expect(stale.code, 4);
      expect(file.readAsStringSync(), 'New version');
      expect((await call('read-again', 'read_file', path)).code, 0);

      final deleted = await call(
        'delete',
        'delete_file',
        path,
        permissionMode: permissionMode,
        sandbox: sandbox,
        decide: (_) async => 'once',
      );
      expect(deleted.code, 0);
      expect(file.existsSync(), false);
      final events = Session.history(
        session,
      ).where((e) => e['runId'] == deleted.turnId);
      final proposal = events.singleWhere(
        (e) => e['type'] == 'policyEvaluated' && e['phase'] == 'proposal',
      );
      expect(proposal['resource'], isNot(contains('sandbox')));
      expect(proposal['verdict'], verdict);
      expect(proposal['deciding']['code'], reason);
      expect(
        events.where((e) => e['type'] == 'approvalRequested'),
        hasLength(verdict == 'ask' ? 1 : 0),
      );
    }, skip: verified && !Platform.isMacOS ? 'macOS Seatbelt test' : false);
  }

  test('overlapping exact or fuzzy candidates leave file bytes unchanged', () {
    final tools = Workspace(work).tools(writable: true);
    final mutate = tools['edit_file']!;
    for (final (text, replaceAll) in [
      ('a\na\na\n', false),
      ('a \na \na\n', false),
      ('a \na \na\n', true),
    ]) {
      file.writeAsStringSync(text);
      final before = file.readAsBytesSync();
      tools['read_file']!.execute({'path': 'note.txt'});
      final args = {
        'path': 'note.txt',
        'oldText': 'a\na',
        'newText': 'X',
        'replaceAll': replaceAll,
      };
      final ambiguous = throwsA(
        isA<ToolFailure>().having((e) => e.reason, 'reason', 'ambiguousMatch'),
      );
      expect(() => mutate.diff!(args), ambiguous);
      expect(() => mutate.execute(args), ambiguous);
      expect(file.readAsBytesSync(), before);
    }
  });

  test('an interrupted delete reconciles as applied', () async {
    final expectedVersion = Workspace(work).observe('note.txt');
    final durable = DurableSession(session);
    final outcome = await durable.submit('delete', 'delete', (
      history,
      _,
    ) async {
      if (history.last['role'] == 'tool') return Reply.answer('finished');
      return Reply.call('delete_file', {
        'path': 'note.txt',
        'expectedVersion': expectedVersion,
      });
    }, (_) async => true);
    expect(outcome.status, 'completed');
    expect(file.existsSync(), false);
    final records = durable.transcript.events;
    final started = records.indexWhere(
      (event) => event['type'] == 'toolStarted',
    );
    // Preserve the durable evidence available if the process exited after unlink.
    File(p.join(session.path, 'events.jsonl')).writeAsStringSync(
      records
          .take(started + 1)
          .map((record) => jsonEncode(record) + '\n')
          .join(),
    );
    final result = await durable.reconcile(
      records[started]['toolCallId'],
      'reconcile',
    );
    expect(result['outcome'] ?? result['result']?['outcome'], 'applied');
  });
}
