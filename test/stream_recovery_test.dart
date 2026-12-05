import 'dart:io';
import 'package:flutter_agent_harness/session.dart';
import 'package:test/test.dart';

void main() {
  for (final hook in ['questionAsked', 'budgetReserved']) {
    test(
      'reopening after $hook closes interrupted work exactly once',
      () async {
        final root = Directory.systemTemp.createTempSync();
        addTearDown(() => root.deleteSync(recursive: true));
        final work = Directory('${root.path}/work')..createSync();
        final store = '${root.path}/store';
        Future<ProcessResult> cli(List<String> args, {bool crash = false}) =>
            Process.run(Platform.resolvedExecutable, [
              'example/harness.dart',
              ...args,
              '--store',
              store,
            ], environment: crash ? {'HARNESS_TEST_EXIT_AFTER': hook} : null);
        final id = (await cli([
          'new',
          '--workspace',
          work.path,
        ])).stdout.toString().trim();
        final run = await cli([
          'send',
          '--id',
          id,
          '--model',
          'scripted-stream',
          '--token-budget',
          '50000',
          '--non-interactive',
          '--message',
          'ask Proceed? options yes|no',
        ], crash: true);
        expect(run.exitCode, 99, reason: run.stderr.toString());
        final next = await cli(['send', '--id', id, '--message', 'report']);
        expect(next.exitCode, 0, reason: next.stderr.toString());
        final rows = Session.history(Directory('$store/$id'));
        final event = rows.singleWhere(
          (e) =>
              e['type'] ==
                  (hook == 'questionAsked'
                      ? 'questionClosed'
                      : 'budgetSettled') &&
              e['recovered'] == true,
        );
        if (hook == 'questionAsked')
          expect(event['reason'], 'interrupted');
        else
          expect(
            event['actual']['tokens'],
            rows.singleWhere((e) => e['type'] == 'budgetReserved')['tokens'],
          );
      },
    );
  }
}
