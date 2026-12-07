import 'dart:io';

import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/workspace.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  File file(String path, [String content = 'Hit 42\n']) {
    final rootPath = root.path;
    final file = File('$rootPath/$path')..createSync(recursive: true);
    return file..writeAsStringSync(content);
  }

  setUp(() {
    root = Directory.systemTemp.createTempSync('harness-search-');
    addTearDown(() => root.deleteSync(recursive: true));
    file('.git/config');
    file(
      '.gitignore',
      'ignored.txt\ntrash/\n*.log\n!keep.log\n/root-only.txt\nfile[!0].txt\n',
    );
    file('sub/.gitignore', 'private.txt\n!ignored.txt\n');
    for (final path in [
      'ignored.txt',
      'sub/ignored.txt',
      'sub/private.txt',
      'trash/keep.log',
      'other.log',
      'keep.log',
      'a.txt',
      'sub/z.txt',
      'root-only.txt',
      'sub/root-only.txt',
      'build/output.txt',
      'node_modules/pkg/index.txt',
      '.dart_tool/cache.txt',
      'Pods/library.txt',
      '.venv/install.txt',
      'file0.txt',
      'file1.txt',
    ]) {
      file(path);
    }
    file('no-match.txt', 'quiet');
    file('binary.txt').writeAsBytesSync([72, 105, 116, 32, 52, 50, 0]);
    final large = file('large.txt').openSync(mode: FileMode.append);
    try {
      large.truncateSync(4 * 1024 * 1024 + 1);
    } finally {
      large.closeSync();
    }
  });

  for (final useRg in [true, false]) {
    final engine = useRg ? 'rg' : 'Dart fallback';
    test('$engine filters, scopes and pages workspace search', () async {
      final search = Workspace(
        root,
        ripgrep: useRg ? 'rg' : 'missing-harness-rg',
      ).tools()['search_text']!;
      final log = MemoryLog();
      final args = {
        'query': r'^hit \d+$',
        'regex': true,
        'caseSensitive': false,
        'include': '*.txt',
        'limit': 2,
      };
      await Run(
        log: log,
        tools: {'search_text': search},
        model: (history, _) async {
          if (history.last['role'] != 'tool')
            return Reply.call('search_text', args);
          return Reply.answer('searched');
        },
      ).execute('search the fixture');
      final result =
          log.events.singleWhere(
                (event) => event['type'] == 'toolFinished',
              )['result']
              as Json;
      expect(result['total'], 5, reason: '$result');
      expect(result['searched'], contains('a.txt'));
      if (useRg &&
          Platform.isMacOS &&
          (await Process.run('which', ['rg'])).exitCode == 0) {
        // rg emits begin/end records only for matching files.
        expect(result['searched'], isNot(contains('no-match.txt')));
      }
      List<String> paths(Json page) => (page['matches'] as List)
          .map((row) => row['path'] as String)
          .toList();
      expect(paths(result), ['a.txt', 'file0.txt']);
      final second = search.execute({...args, 'cursor': result['nextCursor']});
      expect(paths(second), ['sub/ignored.txt', 'sub/root-only.txt']);
      expect(paths(search.execute({...args, 'cursor': second['nextCursor']})), [
        'sub/z.txt',
      ]);
      expect(paths(search.execute({...args, 'path': 'ignored.txt'})), isEmpty);
      expect(paths(search.execute({...args, 'path': 'sub/z.txt'})), [
        'sub/z.txt',
      ]);
      expect(paths(search.execute({...args, 'path': 'sub', 'limit': 10})), [
        'sub/ignored.txt',
        'sub/root-only.txt',
        'sub/z.txt',
      ]);
      expect(paths(search.execute({'query': 'hit'})), isEmpty);
      expect(
        paths(search.execute({'query': 'Hit 42', 'include': '**/*.log'})),
        ['keep.log'],
      );
      expect(
        () => search.execute({
          ...args,
          'cursor': result['nextCursor'],
          'caseSensitive': true,
        }),
        throwsA(
          isA<ToolFailure>().having(
            (error) => error.reason,
            'reason',
            'invalidCursor',
          ),
        ),
      );
      expect(
        () => search.execute({'query': '[', 'regex': true}),
        throwsA(
          isA<ToolFailure>().having(
            (error) => error.reason,
            'reason',
            'invalidRegex',
          ),
        ),
      );
    });
  }

  test('glob orders by path or newest modification time with stable ties', () {
    final previous = DateTime.utc(2024);
    final newer = DateTime.utc(2025);
    file('sub/a.md').setLastModifiedSync(previous);
    file('sub/b.md').setLastModifiedSync(newer);
    file('sub/c.md').setLastModifiedSync(newer);
    final glob = Workspace(root).tools()['glob_files']!.execute;
    final args = {
      'path': 'sub',
      'include': 'sub/*.md',
      'orderBy': 'modified',
      'limit': 1,
    };
    final first = glob(args);
    expect(first['files'].single['path'], 'sub/b.md');
    expect(first['files'].single['modifiedAt'], newer.toIso8601String());
    final next = glob({...args, 'cursor': first['nextCursor'], 'limit': 2});
    expect(next['files'].map((row) => row['path']), ['sub/c.md', 'sub/a.md']);
    expect(next['hasMore'], false);
    expect(
      glob({...args, 'orderBy': 'path'})['files'].single['path'],
      'sub/a.md',
    );
    expect(
      () => glob({...args, 'cursor': first['nextCursor'], 'orderBy': 'path'}),
      throwsA(isA<ToolFailure>()),
    );
  });
}
