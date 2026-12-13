import 'dart:async';
import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleStore;

void main() {
  for (final mutation in ['pause', 'delete', 'pauseFails']) {
    test('a committed claim survives concurrent $mutation', () async {
      final db = ExampleStore();
      final entered = Completer<void>(),
          release = Completer<void>(),
          called = Completer<Json>();
      final jobs = <Json>[];
      final schedules = await ScheduleManager.open(
        db,
        namespace: 'race',
        run: (job, started) async {
          jobs.add(job);
          called.complete(job);
          started('s1');
          return 0;
        },
        onError: (e, _) {
          if (mutation != 'pauseFails') fail('$e');
        },
      );
      final id =
          (await schedules.addAsync(
                prompt: 'job',
                workspace: 'tenant',
                everySeconds: 1,
                maxRuns: 2,
              ))['id']
              as String;
      db.beforeCommit = (batch) async {
        final row = batch.rows.last['record'];
        if (!entered.isCompleted && row?['lastStatus'] == 'running') {
          entered.complete();
          await release.future;
        } else if (mutation == 'pauseFails') {
          throw StateError('late failure');
        }
      };
      await entered.future;
      final action = mutation == 'delete'
          ? schedules.deleteAsync(id)
          : schedules.pauseAsync(id);
      final outcome = mutation == 'pauseFails'
          ? throwsA(isA<HostFailure>())
          : completes;
      final checked = expectLater(action, outcome);
      expect(jobs, isEmpty);
      release.complete();
      await checked;
      expect(
        (await called.future.timeout(const Duration(seconds: 2)))['occurrence'],
        1,
      );
      await expectLater(schedules.close(), outcome);
      expect(jobs, hasLength(1));
      if (mutation == 'delete') expect(schedules.list(), isEmpty);
      if (mutation == 'pause') expect(schedules.list().single['paused'], true);
    });
  }

  test(
    'slow add returns its committed ID independently of failed first claim',
    () async {
      final db = ExampleStore();
      final errors = Completer<Object>();
      var calls = 0;
      final manager = await ScheduleManager.open(
        db,
        namespace: 'add',
        run: (_, _) async {
          calls++;
          return 0;
        },
        onError: (e, _) => errors.complete(e),
      );
      db.beforeCommit = (batch) async {
        final row = batch.rows.single['record'];
        if (row['runs'] == 0) {
          await Future<void>.delayed(const Duration(milliseconds: 1100));
          expect(manager.hasPendingWork, isFalse);
          expect(manager.list(), isEmpty);
        } else {
          throw StateError('claim failed');
        }
      };
      final added = await manager.addAsync(
        prompt: 'job',
        workspace: 'tenant',
        everySeconds: 1,
        maxRuns: 1,
      );
      expect(added['id'], db.data.values.single.rows.single['id']);
      expect(await errors.future, isA<HostFailure>());
      expect(manager.list().single['runs'], 0);
      expect(calls, 0);
      await expectLater(manager.close(), throwsA(isA<HostFailure>()));
    },
  );

  test(
    'async recovery finds the owning session after interrupted projection',
    () async {
      final db = ExampleStore();
      final sessions = Sessions(db);
      final created = Completer<String>(), release = Completer<void>();
      var runs = 0, lookups = 0;
      Future<ScheduleManager> open() => ScheduleManager.open(
        db,
        namespace: 'link',
        run: (job, started) async {
          runs++;
          final id = await sessions.create(
            workspace: job['workspace'],
            schedule: (id: job['scheduleId'], occurrence: job['occurrence']),
          );
          created.complete(id);
          await release.future;
          return 0;
        },
        recoverSession: (id, occurrence) async {
          lookups++;
          final row =
              (await sessions.session(await created.future).history()).first;
          expect(row['schedule'], {'id': id, 'occurrence': occurrence});
          return row['sessionId'] as String;
        },
        onError: (e, _) => fail('$e'),
      );
      final manager = await open();
      final row = await manager.addAsync(
        prompt: 'job',
        workspace: 'tenant',
        everySeconds: 1,
        maxRuns: 1,
      );
      final id = await created.future;
      final closing = manager.close();
      release.complete();
      await closing;
      for (var i = 0; i < 2; i++) {
        final reopened = await open();
        final result = reopened.list().single;
        expect(result['lastStatus'], 'interrupted');
        expect(result['lastSessionId'], id);
        expect(result['id'], row['id']);
        await reopened.close();
      }
      expect(runs, 1);
      expect(lookups, 1);
    },
  );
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
