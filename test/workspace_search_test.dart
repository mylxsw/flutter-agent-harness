import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/workspace.dart';
import 'package:path/path.dart' as p;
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

  test('prefilter checks every batch before passing candidate paths', () {
    final temp = Directory.systemTemp.createTempSync('filter-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final old = Directory(p.join(root.path, 'many'))..createSync();
    final other = Directory(p.join(temp.path, 'other'))..createSync();
    for (final dir in [old, other]) {
      for (var i = 0; i < 135; i++)
        File('${dir.path}/$i').writeAsStringSync('Hit');
    }
    final flag = File(p.join(temp.path, 'invoked'));
    final filter = File(p.join(temp.path, 'filter'))
      ..writeAsStringSync(
        '#!/bin/sh\nset -e\necho go >> "${flag.path}"\nif [ ! -L "${old.path}" ]; then mv "${old.path}" "${old.path}.old"; ln -s "${other.path}" "${old.path}"; fi\n',
      );
    Process.runSync('chmod', ['700', filter.path]);
    final workspace = Workspace(root, ripgrep: filter.path);
    expect(
      () => workspace.search({'path': 'many', 'query': 'Hit'}),
      throwsA(isA<ToolFailure>()),
    );
    expect(flag.readAsLinesSync(), hasLength(1));
  }, skip: Platform.isWindows);
  for (final replaceRoot in [true, false]) {
    test('prefilter cannot redirect a search root=$replaceRoot', () {
      final temp = Directory.systemTemp.createTempSync('redirect-');
      addTearDown(() => temp.deleteSync(recursive: true));
      final before = Directory(p.join(temp.path, 'before'))..createSync();
      final after = Directory(p.join(temp.path, 'after'))..createSync();
      for (final dir in [before, after])
        File(p.join(dir.path, 'same.txt')).writeAsStringSync('Hit ${dir.path}');
      final filter = File(p.join(temp.path, 'filter'));
      final from = replaceRoot ? before.path : p.join(before.path, 'same.txt');
      final to = replaceRoot ? after.path : p.join(after.path, 'same.txt');
      filter.writeAsStringSync(
        '#!/bin/sh\nset -e\nmv "$from" "$from.old"\nln -s "$to" "$from"\n',
      );
      Process.runSync('chmod', ['700', filter.path]);
      final search = Workspace(before, ripgrep: filter.path);
      expect(
        () => search.search({'query': 'Hit'}),
        throwsA(
          isA<ToolFailure>().having(
            (e) => e.reason,
            'reason',
            'workspaceChanged',
          ),
        ),
      );
      expect(Link(from).existsSync(), true);
    }, skip: Platform.isWindows);
  }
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
      expect(result['searched'], containsAll(['a.txt', 'no-match.txt']));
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

  test('Git POSIX classes apply to both search paths and file globbing', () {
    file('.gitignore', 'part[[:digit:]].txt\nmixed[!x[:alpha:]].txt\n');
    file('part1.txt');
    file('partx.txt');
    file('mixed7.txt');
    file('mixedQ.txt');

    final expected = ['mixedQ.txt', 'partx.txt'];
    for (final rg in ['rg', 'missing-harness-rg']) {
      final tools = Workspace(root, ripgrep: rg).tools();
      for (final include in ['part*.txt', 'mixed*.txt']) {
        final result = tools['search_text']!.execute({
          'query': 'Hit 42',
          'include': include,
        });
        final relative = expected.where(
          (path) => path.startsWith(include.split('*').first),
        );
        expect(result['searched'], relative);
        expect((result['matches'] as List).map((row) => row['path']), relative);
        expect(
          (tools['glob_files']!.execute({'include': include})['files'] as List)
              .map((row) => row['path']),
          relative,
        );
      }
    }
  });

  test('Git graph and punct classes preserve a literal leading bang', () {
    final fixture = Directory(p.join(root.path, 'git-fixture'))..createSync();
    final init = Process.runSync('git', [
      'init',
      '-q',
    ], workingDirectory: fixture.path);
    expect(init.exitCode, 0, reason: init.stderr.toString());
    const paths = ['t .txt', 't!.txt', 't-.txt', 't7.txt'];
    for (final path in paths) {
      file('git-fixture/$path');
    }

    for (final (name, expectedIgnored) in [
      ('graph', ['t!.txt', 't-.txt', 't7.txt']),
      ('punct', ['t!.txt', 't-.txt']),
    ]) {
      final pattern = 't[[:$name:]].txt';
      file('git-fixture/.gitignore', '$pattern\n');
      final git = Process.runSync('git', [
        '-c',
        'core.excludesFile=',
        'check-ignore',
        '--',
        ...paths,
      ], workingDirectory: fixture.path);
      expect(git.exitCode, 0, reason: git.stderr.toString());
      final ignored = const LineSplitter().convert(git.stdout as String);
      expect(ignored, expectedIgnored, reason: pattern);
      final retained = paths.where((path) => !ignored.contains(path)).toList();

      for (final ripgrep in ['rg', null]) {
        final search = Workspace(
          fixture,
          ripgrep: ripgrep,
        ).search({'query': 'Hit 42', 'include': 't*.txt'});
        final engine = ripgrep ?? 'Dart';
        expect(search['searched'], retained, reason: '$engine, $pattern');
        expect(
          (search['matches'] as List).map((row) => row['path']),
          retained,
          reason: '$engine, $pattern',
        );
      }
      final glob = Workspace(
        fixture,
      ).tools()['glob_files']!.execute({'include': 't*.txt'});
      expect(
        (glob['files'] as List).map((row) => row['path']),
        retained,
        reason: 'glob_files, $pattern',
      );
    }
  });

  test('literal search reports identical searched, skipped and matches', () {
    file('parity/visible.txt', 'FIND\nother\nFIND');
    file('parity/quiet.txt', 'quiet');
    file('parity/binary.txt').writeAsBytesSync([70, 73, 78, 68, 0]);
    file('parity/invalid.txt').writeAsBytesSync([70, 73, 78, 68, 10, 255]);
    file('parity/large.txt').openSync(mode: FileMode.append)
      ..truncateSync(4 * 1024 * 1024 + 1)
      ..closeSync();
    final args = {'query': 'FIND', 'path': 'parity'};
    final fast = Workspace(root).search(args);
    final fallback = Workspace(
      root,
      ripgrep: 'missing-harness-rg',
    ).search(args);
    expect(fast, fallback);
    expect(fast['searched'], ['parity/quiet.txt', 'parity/visible.txt']);
    expect(fast['skipped'], [
      'parity/binary.txt',
      'parity/invalid.txt',
      'parity/large.txt',
    ]);
    expect(fast['matches'], [
      {'path': 'parity/visible.txt', 'line': 1, 'text': 'FIND'},
      {'path': 'parity/visible.txt', 'line': 3, 'text': 'FIND'},
    ]);
  });

  test('regex uses Dart Unicode semantics with and without ripgrep', () {
    file('regex.txt', 'é\nascii\nkelvin K\n');
    for (final pattern in [r'^\w+$', r'(?<=kelvin )k$']) {
      final args = {
        'query': pattern,
        'regex': true,
        'caseSensitive': pattern == r'^\w+$',
        'path': 'regex.txt',
      };
      final fast = Workspace(root).search(args);
      final fallback = Workspace(root, ripgrep: null).search(args);
      expect(fast, fallback);
      expect(fast['matches'], [
        {
          'path': 'regex.txt',
          'line': pattern == r'^\w+$' ? 2 : 3,
          'text': pattern == r'^\w+$' ? 'ascii' : 'kelvin K',
        },
      ]);
    }
  });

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
