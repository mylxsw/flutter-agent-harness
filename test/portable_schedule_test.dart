import 'dart:async';
import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleStore;

void main() {
  for (final failure in ['none', 'claim', 'result']) {
    test(
      'stored schedule fences claim and closes interrupted fire $failure',
      () async {
        final db = ExampleStore();
        final errors = Completer<Object>(),
            entered = Completer<void>(),
            release = Completer<void>(),
            finished = Completer<void>();
        var calls = 0;
        Future<ScheduleManager> open() => ScheduleManager.open(
          db,
          namespace: 'fixture',
          run: (job, started) async {
            calls++;
            expect(job['occurrence'], 1);
            started('s1');
            return 0;
          },
          onError: (e, _) {
            if (!errors.isCompleted) errors.complete(e);
          },
        );
        final schedules = await open();
        await expectLater(open(), throwsA(isA<SessionBusy>()));
        Future<String> add(int seconds) async => (await schedules.addAsync(
          prompt: 'fixture',
          workspace: 'tenant',
          everySeconds: seconds,
          maxRuns: 1,
        ))['id'];
        final paused = await add(500);
        await schedules.pauseAsync(paused);
        await schedules.deleteAsync(await add(500));
        final bounded = await add(1);
        db.beforeCommit = (batch) async {
          final row = batch.rows.last['record'];
          if (row['lastStatus'] == 'running' && !entered.isCompleted) {
            entered.complete();
            await release.future;
            if (failure == 'claim') throw StateError('claim');
          }
          if (row['lastStatus'] == 'succeeded') {
            if (failure == 'result') throw StateError('result');
            finished.complete();
          }
        };
        await entered.future.timeout(const Duration(seconds: 4));
        expect(schedules.list().last['runs'], 0);
        expect(calls, 0);
        release.complete();
        if (failure == 'none') {
          await finished.future;
          await schedules.close();
        } else {
          expect(await errors.future, isA<HostFailure>());
          await expectLater(schedules.close(), throwsA(isA<HostFailure>()));
        }
        expect(db.owners, isEmpty);
        expect(calls, failure == 'claim' ? 0 : 1);
        if (failure == 'claim') return;
        db.beforeCommit = null;
        final restored = await open();
        expect(restored.list().first['paused'], true);
        expect(restored.list().last, containsPair('id', bounded));
        expect(restored.list().last['lastSessionId'], 's1');
        expect(
          restored.list().last['lastStatus'],
          failure == 'none' ? 'succeeded' : 'interrupted',
        );
        expect(restored.list().last.containsKey('job'), false);
        expect(restored.hasPendingWork, false);
        expect(calls, 1);
        await restored.close();
      },
    );
  }
}
