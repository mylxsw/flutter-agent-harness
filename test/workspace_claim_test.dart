import 'dart:async';
import 'dart:io';
import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleStore;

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
  for (final stored in [false, true]) {
    test(
      'late writer must atomically claim the workspace stored=$stored',
      () async {
        final files = SessionStore(Directory('${root.path}/store'));
        Future<DurableSession> open() async => stored
            ? DurableSession.stored(
                sessions.session(await sessions.create(workspace: 'tenant')),
              )
            : DurableSession(files.create(work), store: files);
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
          final file = File('${a.directory.path}/events.jsonl');
          final lines = file.readAsLinesSync().takeWhile(
            (s) => !s.contains('"type":"toolFinished"'),
          );
          file.writeAsStringSync('${lines.join("\n")}\n', flush: true);
        }
        expect((await a.read()).unresolved, hasLength(1));
        db.beforeCommit = null;
        go.complete();
        await expectLater(late, throwsA(isA<UnknownEffect>()));
        expect(count, 1);
        expect((await b.read()).unresolved, isEmpty);
      },
    );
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
