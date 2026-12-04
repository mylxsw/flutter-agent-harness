import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';

void main() {
  test(
    'observer reconnects by sequence while a separate writer waits for approval',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/work')..createSync();
      final file = File('${work.path}/module.txt')..writeAsStringSync('Alpha');
      List<String> command(List<String> args) => [
        'example/harness.dart',
        ...args,
        '--store',
        '${root.path}/store',
      ];
      Future<ProcessResult> cli(List<String> args) =>
          Process.run(Platform.resolvedExecutable, command(args));
      final id = (await cli([
        'new',
        '--workspace',
        work.path,
      ])).stdout.toString().trim();
      final target = ['--id', id];
      await cli([
        'send',
        ...target,
        '--request-id',
        '1',
        '--message',
        'Find references to Alpha',
      ]);
      final before = const LineSplitter().convert(
        (await cli(['events', ...target])).stdout as String,
      );
      final observer = await Process.start(
        Platform.resolvedExecutable,
        command([
          'events',
          '--follow',
          ...target,
          '--after',
          '${before.length}',
        ]),
      );
      unawaited(observer.stderr.drain<void>());
      addTearDown(() async {
        observer.kill();
        await observer.exitCode;
      });
      final observed = <int>[];
      final pending = Completer<void>();
      observer.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(
            (line) {
              final event = jsonDecode(line);
              observed.add(event['sequence'] as int);
              if (event['type'] == 'approvalRequested') pending.complete();
            },
            onDone: () {
              if (!pending.isCompleted)
                pending.completeError(
                  StateError('Observer exited before approval'),
                );
            },
          );
      final change = [
        'send',
        ...target,
        '--request-id',
        '2',
        '--message',
        'Replace Alpha with Beta',
      ];
      final writer = await Process.start(
        Platform.resolvedExecutable,
        command(change),
      );
      unawaited(writer.stderr.drain<void>());
      unawaited(writer.stdout.drain<void>());
      addTearDown(() async {
        writer.kill();
        await writer.exitCode;
      });
      await pending.future.timeout(const Duration(seconds: 25));
      final rival = await cli([...change, '--decision', 'approve']);
      expect(rival.exitCode, isNot(0));
      expect(rival.stdout, contains('active'));
      expect(rival.exitCode, 6);
      final competing = await cli([...change, '--request-id', 'other']);
      expect(competing.exitCode, 6);
      final cancellation = await cli([
        'cancel',
        ...target,
        '--request-id',
        'stop',
      ]);
      expect(cancellation.stdout, contains('Cancel requested'));
      await cli(['cancel', ...target, '--request-id', 'stop']);
      expect(await writer.exitCode.timeout(const Duration(seconds: 5)), 3);
      expect(file.readAsStringSync(), 'Alpha');
      observer.kill();
      await observer.exitCode;
      final resumed = const LineSplitter()
          .convert(
            (await cli([
                  'events',
                  ...target,
                  '--after',
                  '${observed.last}',
                ])).stdout
                as String,
          )
          .map((s) => jsonDecode(s)['sequence']);
      final combined = [...observed, ...resumed];
      expect(
        combined,
        List.generate(combined.length, (i) => before.length + i + 1),
      );
      expect(
        (await cli([...change, '--decision', 'approve'])).stdout,
        contains('cancelled'),
      );
      expect(file.readAsStringSync(), 'Alpha');
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
