import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';

void main() {
  test(
    'reopen uses actual search evidence for exactly one approved edit',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final workspace = Directory('${root.path}/project')..createSync();
      final source = File('${workspace.path}/unexpected.txt')
        ..writeAsStringSync('use Alpha here\n');
      Future<List<dynamic>> cli(List<String> args) async {
        final result = await Process.run(Platform.resolvedExecutable, [
          'example/harness.dart',
          ...args,
          '--store',
          '${root.path}/store',
        ]);
        expect(result.exitCode, 0, reason: result.stderr.toString());
        if (args.first == 'new')
          return [
            {'sessionId': result.stdout.toString().trim()},
          ];
        if (args.first == 'send') return [];
        return const LineSplitter()
            .convert(result.stdout as String)
            .map(jsonDecode)
            .toList();
      }

      final id =
          (await cli([
                'new',
                '--workspace',
                workspace.path,
              ])).single['sessionId']
              as String;
      final session = ['--id', id];
      await cli([
        'send',
        ...session,
        '--request-id',
        'one',
        '--message',
        'Find references to Alpha',
      ]);
      expect((await cli(['list'])).single['sessionId'], id);
      final events = await cli(['events', ...session]);
      expect(
        events
            .where(
              (e) => e['name'] == 'read_file' && e['type'] == 'toolFinished',
            )
            .single['result']['content'],
        'use Alpha here\n',
      );
      final change = [
        'send',
        ...session,
        '--request-id',
        'two',
        '--message',
        'Replace Alpha with Beta',
        '--decision',
        'approve',
      ];
      await cli(change);
      await cli(change);
      final all = await cli(['events', ...session]);
      expect(
        all.where((e) => e['type'] == 'toolStarted').map((e) => e['name']),
        ['search_text', 'read_file', 'edit_file'],
      );
      expect(source.readAsStringSync(), 'use Beta here\n');
    },
  );
}
