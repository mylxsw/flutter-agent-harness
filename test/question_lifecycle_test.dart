import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';

void main() {
  for (final expire in [false, true]) {
    test(
      expire
          ? 'expiry is durable and the model receives the expired result'
          : 'cancelling a paused question rejects late answers',
      () async {
        final root = Directory.systemTemp.createTempSync();
        addTearDown(() => root.deleteSync(recursive: true));
        final store = '${root.path}/store',
            work = Directory('${root.path}/work')..createSync();
        Future<ProcessResult> cli(List<String> args, {bool later = false}) =>
            Process.run(
              Platform.resolvedExecutable,
              ['example/harness.dart', ...args, '--store', store],
              environment: later ? {'HARNESS_TEST_CLOCK_OFFSET': '120'} : null,
            );
        final id = (await cli([
          'new',
          '--workspace',
          work.path,
        ])).stdout.toString().trim();
        final start = await cli([
          'send',
          '--id',
          id,
          '--non-interactive',
          '--model',
          'scripted-stream',
          '--message',
          'ask Proceed? options yes|no timeout 60',
        ]);
        expect(start.exitCode, 8);
        final question = jsonDecode(
          (await cli(['questions', '--id', id])).stdout,
        )['questionId'];
        if (!expire) expect((await cli(['cancel', '--id', id])).exitCode, 0);
        final late = await cli([
          'answer',
          '--id',
          id,
          '--question',
          question,
          '--choice',
          'yes',
        ], later: expire);
        expect(late.exitCode, 1);
        if (expire) {
          final resumed = await cli(['resume', '--id', id], later: true);
          expect(resumed.exitCode, 0);
          expect(resumed.stdout, contains('Question expired'));
        }
        final rows = File(
          '$store/$id/events.jsonl',
        ).readAsLinesSync().map(jsonDecode).toList();
        expect(
          rows.where((e) => e['type'] == 'questionClosed').single['reason'],
          expire ? 'expired' : 'cancelled',
        );
        if (!expire)
          expect(
            rows.where((e) => e['type'] == 'cancelRequested'),
            hasLength(1),
          );
        expect(rows.where((e) => e['type'] == 'questionAnswered'), isEmpty);
      },
    );
  }
}
