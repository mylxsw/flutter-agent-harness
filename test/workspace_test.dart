import 'dart:io';
import 'package:test/test.dart';
import 'package:flutter_agent_harness/workspace.dart';

void main() {
  late Directory root;
  setUp(() => root = Directory.systemTemp.createTempSync());
  tearDown(() => root.deleteSync(recursive: true));
  test('read-only tools list, search and read scoped text', () {
    File('${root.path}/note').writeAsStringSync('first\nmarker');
    final tools = Workspace(root).tools();
    expect(
      tools.keys,
      unorderedEquals(['list_dir', 'read_file', 'search_text', 'glob_files']),
    );
    expect(tools['list_dir']!.execute({})['entries'], ['note']);
    expect(
      tools['search_text']!.execute({
        'query': 'marker',
      })['matches'].single['line'],
      2,
    );
    expect(
      tools['read_file']!.execute({'path': 'note'})['content'],
      'first\nmarker',
    );
    for (final path in ['../outside', root.path, r'C:\outside']) {
      expect(
        () => tools['read_file']!.execute({'path': path}),
        throwsArgumentError,
      );
    }
  });
  test(
    'a symbolic link cannot expose an external file',
    () {
      final outside = File(
        '${root.parent.path}/${root.uri.pathSegments.reversed.skip(1).first}-outside',
      )..writeAsStringSync('secret');
      addTearDown(outside.deleteSync);
      Link('${root.path}/link').createSync(outside.path);
      final tools = Workspace(root).tools();
      expect(
        () => tools['read_file']!.execute({'path': 'link'}),
        throwsArgumentError,
      );
      expect(
        tools['search_text']!.execute({'query': 'secret'})['matches'],
        isEmpty,
      );
    },
    skip: Platform.isWindows
        ? 'Creating symlinks requires Windows developer privileges'
        : false,
  );
}
