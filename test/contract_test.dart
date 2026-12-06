import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';

void main() {
  for (final point in [
    'approvalRequested',
    'toolStarted',
    'effectApplied',
    'toolFinished',
  ]) {
    test('contract CLI recovers $point and guards sibling sessions', () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final w = Directory('${root.path}/work')..createSync();
      final note = File('${w.path}/note.txt')
        ..writeAsStringSync('Status: draft');
      Future<ProcessResult> cli(List<String> args, {String? crash}) =>
          Process.run(
            Platform.resolvedExecutable,
            ['example/harness.dart', ...args, '--store', '${root.path}/store'],
            environment: {if (crash != null) 'HARNESS_TEST_EXIT_AFTER': crash},
          );
      Future<String> create() async {
        final r = await cli(['new', '--workspace', w.path]);
        expect(r.exitCode, 0, reason: r.stderr.toString());
        return r.stdout.toString().trim();
      }

      final id = await create(), other = await create();
      List<String> send(String session, String task) => [
        'send',
        '--id',
        session,
        '--message',
        task,
        '--decision',
        'approve',
      ];
      final interrupted = await cli(
        send(id, 'replace draft with ready'),
        crash: point,
      );
      expect(interrupted.exitCode, 99, reason: interrupted.stderr.toString());
      final unknown = ['toolStarted', 'effectApplied'].contains(point);
      final show = await cli(['show', '--id', id]);
      if (unknown) {
        expect(show.stdout, contains('Unresolved write'));
        expect((await cli(send(other, 'report'))).exitCode, 5);
        expect((await cli(send(id, 'report'))).exitCode, 5);
        final events = (await cli(['events', '--id', id])).stdout.toString();
        final call =
            jsonDecode(const LineSplitter().convert(events).last)['toolCallId']
                as String;
        final resolve = await cli(['resolve', '--id', id, '--call', call]);
        expect(resolve.exitCode, 0, reason: resolve.stderr.toString());
        expect(
          resolve.stdout,
          contains(point == 'toolStarted' ? 'notApplied' : 'applied'),
        );
      }
      if (point == 'approvalRequested') {
        // The unanswered approval survives as a pause: a new message reports
        // it, and only an explicit decision on resume settles it.
        expect((await cli(send(id, 'report'))).exitCode, 7);
        expect(note.readAsStringSync(), 'Status: draft');
        final deny = await cli(['resume', '--id', id, '--decision', 'deny']);
        expect(deny.exitCode, 2, reason: deny.stderr.toString()); // denied
      }
      final report = await cli(send(id, 'report'));
      expect(report.exitCode, 0, reason: report.stderr.toString());
      expect(
        note.readAsStringSync(),
        ['effectApplied', 'toolFinished'].contains(point)
            ? 'Status: ready'
            : 'Status: draft',
      );
      final log = File('${root.path}/store/$id/events.jsonl');
      expect(
        (await cli(['events', '--id', id, '--after', '0'])).stdout,
        log.readAsStringSync(),
      );
      final invalid = await cli(['events', '--id', id, '--after', '9999']);
      expect(invalid.exitCode, 1);
      expect(invalid.stdout, isEmpty);
    }, timeout: const Timeout(Duration(minutes: 2)));
  }
}
