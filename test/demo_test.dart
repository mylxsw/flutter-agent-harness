import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';

void main() {
  for (final decision in ['approve', 'deny', 'cancel']) {
    test(
      'CLI $decision, inspect, replay and detect an interrupted write',
      () async {
        final dir = Directory.systemTemp.createTempSync();
        addTearDown(() => dir.deleteSync(recursive: true));
        final workspace = '${dir.path}/work', session = '${dir.path}/session';
        Future<ProcessResult> cli(
          String action, [
          List<String> extra = const [],
        ]) => Process.run(Platform.resolvedExecutable, [
          'example/demo.dart',
          action,
          if (action != 'replay') ...['--workspace', workspace],
          '--session',
          session,
          ...extra,
        ]);
        expect((await cli('init')).exitCode, 0);
        final file = File('$workspace/note.txt');
        final before = file.readAsStringSync();
        final run = await cli(
          'run',
          decision == 'cancel'
              ? ['--cancel-at-approval']
              : ['--decision', decision],
        );
        expect(
          run.exitCode,
          {'approve': 0, 'deny': 2, 'cancel': 3}[decision],
          reason: run.stderr as String,
        );
        for (final text in [
          'search_text',
          'read_file',
          '--- a/note.txt',
          'Approve',
        ]) {
          expect(run.stdout, contains(text));
        }
        final content = file.readAsStringSync(),
            modified = file.lastModifiedSync();
        expect(
          content,
          decision == 'approve'
              ? before.replaceFirst('draft', 'ready')
              : before,
        );
        final replay = await cli('replay');
        expect(replay.exitCode, 0);
        expect(replay.stdout, contains('Replay'));
        expect(file.lastModifiedSync(), modified);
        if (decision == 'approve') {
          final log = File('$session/events.jsonl');
          final rows = log.readAsLinesSync();
          final started = rows.indexWhere((s) {
            final e = jsonDecode(s);
            return e['type'] == 'toolStarted' && e['name'] == 'edit_file';
          });
          log.writeAsStringSync(
            '${rows.take(started + 1).join('\n')}\n{"partial"',
          );
          expect(
            (await cli('replay')).stdout,
            contains('Unresolved write: note.txt'),
          );
          expect(file.readAsStringSync(), content);
        }
      },
    );
  }
}
