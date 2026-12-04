import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/durable.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:test/test.dart';

void main() {
  test(
    'a durable cancel request wins over a late yes before the next poll',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/w')..createSync();
      final session = DurableSession(
        SessionStore(Directory('${root.path}/store')).create(work),
      );
      final result = await session.submit(
        'r',
        'write',
        (h, t) async => Reply.call('write_file', {'path': 'x', 'content': 'x'}),
        (e) async {
          expect(session.cancel('stop'), isNotNull);
          return true;
        },
      );
      expect(result.status, 'cancelled');
      expect(
        session.transcript.events.where((e) => e['type'] == 'approvalDecided'),
        isEmpty,
      );
      expect(File('${work.path}/x').existsSync(), false);
    },
  );
  test('late approval after cancelled turn never starts an effect', () async {
    final root = Directory.systemTemp.createTempSync();
    addTearDown(() => root.deleteSync(recursive: true));
    final work = Directory('${root.path}/w')..createSync();
    final dir = SessionStore(Directory('${root.path}/store')).create(work);
    final session = DurableSession(dir);
    final decision = Completer<bool>(),
        pending = Completer<void>(),
        token = Cancellation();
    final run = session.submit(
      'write',
      'write',
      (h, t) async => Reply.call('write_file', {'path': 'x', 'content': 'x'}),
      (e) {
        pending.complete();
        return decision.future;
      },
      cancel: token,
    );
    await pending.future;
    token.cancel();
    expect((await run).status, 'cancelled');
    decision.complete(true);
    await Future<void>.delayed(Duration.zero);
    final events = session.transcript.events;
    expect(
      events.where(
        (e) => e['type'] == 'approvalDecided' || e['type'] == 'toolStarted',
      ),
      isEmpty,
    );
    expect(events.where((e) => e['type'] == 'cancelRequested'), hasLength(1));
    expect(File('${work.path}/x').existsSync(), false);
  });

  test(
    'simultaneous writers, live reconnect and raw journal equality',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/w')..createSync();
      File('${work.path}/a').writeAsStringSync('draft');
      final dir = SessionStore(Directory('${root.path}/store')).create(work);
      Future<Process> start(List<String> args) => Process.start(
        Platform.resolvedExecutable,
        ['example/harness.dart', ...args, '--session', dir.path],
      );
      final reader = await start(['events', '--follow']);
      unawaited(reader.stderr.drain<void>());
      addTearDown(() async {
        reader.kill();
        await reader.exitCode;
      });
      final inputs = await Future.wait([
        for (final id in ['a', 'b'])
          start([
            'send',
            '--request-id',
            id,
            '--message',
            'replace draft with ready',
          ]),
      ]);
      for (final p in inputs) {
        unawaited(p.stderr.drain<void>());
        unawaited(p.stdout.drain<void>());
        addTearDown(() async {
          p.kill();
          await p.exitCode;
        });
      }
      final prefix = StringBuffer();
      var last = 0;
      await for (final line
          in reader.stdout
              .transform(utf8.decoder)
              .transform(const LineSplitter())) {
        prefix.writeln(line);
        final event = jsonDecode(line);
        last = event['sequence'] as int;
        if (event['type'] == 'approvalRequested') break;
      }
      reader.kill();
      await reader.exitCode;
      final loser = await Future.any(
        inputs.map((p) async => (p, await p.exitCode)),
      );
      expect(loser.$2, 6);
      final survivor = inputs.firstWhere((p) => p != loser.$1);
      final resumed = await start([
        'events',
        '--after',
        '$last',
        '--follow',
        '--stop-after-run',
      ]);
      unawaited(resumed.stderr.drain<void>());
      addTearDown(() async {
        resumed.kill();
        await resumed.exitCode;
      });
      final suffix = resumed.stdout.transform(utf8.decoder).join();
      survivor.stdin.writeln('y');
      await survivor.stdin.flush();
      expect(await survivor.exitCode, 0);
      expect(await resumed.exitCode, 0);
      final file = File('${dir.path}/events.jsonl');
      expect('${prefix.toString()}${await suffix}', file.readAsStringSync());
      expect(
        Session.history(dir).where((e) => e['type'] == 'runStarted'),
        hasLength(1),
      );
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
