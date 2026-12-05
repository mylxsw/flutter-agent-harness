import 'dart:io';
import 'package:flutter_agent_harness/workspace.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late Map<String, Tool> tools;
  setUp(() {
    dir = Directory.systemTemp.createTempSync();
    tools = Workspace(dir).tools(writable: true);
  });
  tearDown(() => dir.deleteSync(recursive: true));
  test('a targeted edit shows its location with three context lines', () {
    final f = File('${dir.path}/a')
      ..writeAsStringSync([for (var i = 1; i <= 11; i++) 'line $i'].join('\n'));
    final args = {
      'path': 'a',
      'expectedVersion': Workspace(dir).observe('a'),
      'oldText': 'line 6',
      'newText': 'six',
    };
    final diff = tools['edit_file']!.diff!(args);
    expect(
      diff,
      contains(
        '@@ -3,7 +3,7 @@\n line 3\n line 4\n line 5\n-line 6\n+six\n line 7',
      ),
    );
    expect(diff, isNot(contains('line 11')));
    expect(f.existsSync(), true);
  });
  test('keyset pages survive insertions and reject unrelated cursors', () {
    for (final n in ['b', 'c', 'd'])
      File('${dir.path}/$n').writeAsStringSync('hit');
    final page = tools['list_dir']!.execute({'limit': 2});
    expect(page['entries'], ['b', 'c']);
    File('${dir.path}/a').createSync();
    expect(
      tools['list_dir']!.execute({'cursor': page['nextCursor']})['entries'],
      ['d'],
    );
    expect(
      () => tools['search_text']!.execute({
        'query': 'hit',
        'cursor': page['nextCursor'],
      }),
      throwsA(anything),
    );
  });
  test('range keeps original terminators and whole-file version', () {
    File('${dir.path}/a').writeAsStringSync('one\r\ntwo\nthree');
    final read = tools['read_file']!.execute;
    final page = read({'path': 'a', 'startLine': 1, 'endLine': 1});
    expect(page['content'], 'one\r\n');
    expect(page['version'], read({'path': 'a'})['version']);
  });
  test(
    'targeted edits reject ambiguity and writes require a current version',
    () {
      final f = File('${dir.path}/a')..writeAsStringSync('cat cat');
      final version = tools['read_file']!.execute({'path': 'a'})['version'];
      final args = {
        'path': 'a',
        'expectedVersion': version,
        'oldText': 'cat',
        'newText': 'dog',
      };
      expect(
        () => tools['edit_file']!.execute(args),
        throwsA(predicate((e) => e.toString().contains('ambiguousMatch'))),
      );
      expect(f.readAsStringSync(), 'cat cat');
      expect(
        tools['edit_file']!.execute({
          ...args,
          'replaceAll': true,
        })['replacements'],
        2,
      );
      expect(
        () => tools['write_file']!.execute({
          'path': 'a',
          'content': 'new',
          'expectedVersion': version,
        }),
        throwsA(isA<Conflict>()),
      );
      final latest = tools['read_file']!.execute({'path': 'a'})['version'];
      tools['write_file']!.execute({
        'path': 'a',
        'expectedVersion': latest,
        'content': 'new',
      });
      expect(f.readAsStringSync(), 'new');
    },
  );
}
