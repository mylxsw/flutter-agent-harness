import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';
import '../example/constraints.dart';

void main() {
  test('session cost limits require a price before accepting work', () {
    expect(() => pricesFor({'--cost': '1.00'}), throwsFormatException);
  });

  for (final kind in ['stall', 'deadline', 'costBudget']) {
    test('$kind pauses at a durable boundary', () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/work')..createSync();
      File('${work.path}/note.txt').writeAsStringSync('note');
      final prices = File('${root.path}/prices.json')
        ..writeAsStringSync(
          jsonEncode({
            'schemaVersion': 1,
            'currency': 'USD',
            'prices': {
              'scripted/scripted-stream': {
                'inputPerMillion': 2,
                'outputPerMillion': 10,
              },
            },
          }),
        );
      Future<ProcessResult> cli(List<String> args) => Process.run(
        Platform.resolvedExecutable,
        ['example/harness.dart', ...args, '--store', '${root.path}/store'],
      );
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
        '--message',
        'work 5 on note.txt',
        ...switch (kind) {
          'stall' => ['--stall-repeat', '2'],
          'deadline' => ['--deadline', '2000-01-01T00:00:00Z'],
          _ => ['--cost-budget', '0.001', '--price-table', prices.path],
        },
      ]);
      expect(run.exitCode, 7, reason: '${run.stdout} ${run.stderr}');
      final rows = File(
        '${root.path}/store/$id/events.jsonl',
      ).readAsLinesSync().map(jsonDecode);
      expect(rows.last['reason'], kind);
      expect(
        rows.where((e) => e['type'] == 'toolStarted'),
        hasLength(kind == 'stall' ? 2 : 0),
      );
    });
  }
}
