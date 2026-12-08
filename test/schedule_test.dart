import 'dart:async';
import 'dart:io';

import 'package:flutter_agent_harness/runtime.dart' show Json;
import 'package:flutter_agent_harness/schedule.dart';
import 'package:flutter_agent_harness/session.dart' show SessionBusy;
import 'package:test/test.dart';

void main() {
  test(
    'persists bounded runs, pause and delete without residual timers',
    () async {
      final store = Directory.systemTemp.createTempSync('harness-schedule-');
      addTearDown(() => store.deleteSync(recursive: true));
      final timers = <Timer>[], jobs = <Json>[];
      final heldFire = Completer<int>();
      final failures = <Object>[];
      final timerZone = Zone.current.fork(
        specification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            final timer = parent.createTimer(zone, duration, callback);
            timers.add(timer);
            return timer;
          },
        ),
      );
      ScheduleManager open() => timerZone.run(
        () => ScheduleManager(
          store,
          recoverSession: (id, occurrence) =>
              occurrence == 1 && jobs.lastOrNull?['scheduleId'] == id
              ? 'recovered-fixture'
              : null,
          run: (job, sessionStarted) async {
            jobs.add(job);
            if (job['prompt'] != 'hold')
              sessionStarted('fixture-${jobs.length}');
            return job['prompt'] == 'hold' ? await heldFire.future : 0;
          },
          onError: (error, _) => failures.add(error),
        ),
      );

      var manager = open();
      addTearDown(() async {
        if (!heldFire.isCompleted) heldFire.complete(0);
        await manager.close();
      });
      expect(open, throwsA(isA<SessionBusy>()));

      Json add(String prompt, int max) => timerZone.run(
        () => manager.add(
          prompt: prompt,
          workspace: store.path,
          everySeconds: 1,
          maxRuns: max,
        ),
      );
      final bounded = add('bounded', 2)['id'] as String;
      final paused = add('paused', 2)['id'] as String;
      final deleted = add('deleted', 2)['id'] as String;
      expect(() => add('invalid', 0), throwsFormatException);
      expect(timerZone.run(() => manager.pause(paused))['nextFireAt'], isNull);
      expect(timerZone.run(() => manager.delete(deleted)), isTrue);
      expect(manager.delete(deleted), isFalse);
      await manager.close();
      expect(timers.where((timer) => timer.isActive), isEmpty);

      manager = open();
      await _until(() => jobs.length == 2);
      final result = manager.list().firstWhere((row) => row['id'] == bounded);
      expect(result, containsPair('lastStatus', 'succeeded'));
      expect(result, containsPair('runs', 2));
      expect(result, containsPair('lastSessionId', 'fixture-2'));
      expect(result, containsPair('nextFireAt', null));
      expect(result, isNot(contains('job')));
      expect(jobs.map((job) => job['prompt']), ['bounded', 'bounded']);
      expect(timers.where((timer) => timer.isActive), isEmpty);

      final hold = add('hold', 1)['id'] as String;
      await _until(() => jobs.length == 3);
      expect(manager.list().last, containsPair('lastStatus', 'running'));
      final closing = manager.close();
      expect(timers.where((timer) => timer.isActive), isEmpty);
      expect(open, throwsA(isA<SessionBusy>()));
      heldFire.complete(0);
      await closing;
      manager = open();
      expect(manager.list().last, containsPair('id', hold));
      expect(manager.list().last, containsPair('lastStatus', 'interrupted'));
      expect(
        manager.list().last,
        containsPair('lastSessionId', 'recovered-fixture'),
      );
      expect(manager.list(), hasLength(3));
      expect(timers.where((timer) => timer.isActive), isEmpty);
      expect(failures, isEmpty);
    },
    skip: Platform.isWindows,
  );
  test(
    'retries publishing the session ID and outcome without rerunning',
    () async {
      final store = Directory.systemTemp.createTempSync('harness-schedule-');
      addTearDown(() => store.deleteSync(recursive: true));
      final index = File('${store.path}/index.json');
      final failures = <Object>[];
      var runs = 0;
      final manager = ScheduleManager(
        store,
        onError: (error, _) => failures.add(error),
        run: (_, sessionStarted) async {
          runs++;
          index.renameSync('${index.path}.backup');
          Directory(index.path).createSync();
          sessionStarted('journal-id');
          return 0;
        },
      );
      addTearDown(manager.close);
      manager.add(
        prompt: 'fixture',
        workspace: store.path,
        everySeconds: 1,
        maxRuns: 1,
      );
      await _until(() => failures.length == 2);
      expect(manager.list().single['lastStatus'], 'running');
      Directory(index.path).deleteSync();
      File('${index.path}.backup').renameSync(index.path);

      await _until(() => manager.list().single['lastStatus'] == 'succeeded');
      expect(failures, everyElement(isA<FileSystemException>()));
      expect(manager.list().single['lastSessionId'], 'journal-id');
      expect(runs, 1);
    },
    skip: Platform.isWindows,
  );
}

Future<void> _until(bool Function() ready) async {
  final elapsed = Stopwatch()..start();
  while (!ready() && elapsed.elapsed < const Duration(seconds: 10)) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  expect(ready(), isTrue);
}
