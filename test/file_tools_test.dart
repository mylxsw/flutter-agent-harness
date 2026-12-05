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
  test(
    'an empty optional observation path uses the confined workspace root',
    () {
      for (final name in ['a', 'b']) {
        File('${dir.path}/$name').writeAsStringSync('hit');
      }
      for (final name in ['list_dir', 'search_text']) {
        final execute = tools[name]!.execute;
        final args = {'limit': 1, if (name == 'search_text') 'query': 'hit'};
        final first = execute(args);
        expect(execute({...args, 'path': '', 'cursor': ''}), first);
        final next = {...args, 'cursor': first['nextCursor']};
        expect(execute({...next, 'path': ''}), execute({...next, 'path': '.'}));
        for (final outside in ['../', dir.absolute.path]) {
          expect(() => execute({...args, 'path': outside}), throwsA(anything));
        }
      }
      expect(
        () => tools['read_file']!.execute({'path': ''}),
        throwsA(anything),
      );
      expect(
        () => tools['write_file']!.execute({'path': '', 'content': 'x'}),
        throwsA(anything),
      );
    },
  );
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
    expect(tools['list_dir']!.execute({'limit': 2, 'cursor': ''}), page);
    expect(
      () => tools['list_dir']!.execute({'cursor': ' '}),
      throwsA(isA<ToolFailure>()),
    );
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
  test('the edit schema distinguishes the match from replacement text', () {
    final props = tools['edit_file']!.modelSchema['properties'];
    expect(props['oldText']['description'], contains('exact substring'));
    expect(
      props['newText']['description'],
      contains('only the matched substring'),
    );
    expect(props['newText']['description'], contains('surrounding'));
  });
  test('redundant edit arguments agree with preview and guarded execution', () {
    final f = File('${dir.path}/a')..writeAsStringSync('Status: draft\n');
    final tool = tools['edit_file']!;
    final args = {
      'path': 'a',
      'expectedVersion': Workspace(dir).observe('a'),
      'oldText': 'draft',
      'newText': 'ready',
      'replaceAll': false,
    };
    for (final content in ['different', 'ready']) {
      final conflict = {...args, 'content': content};
      expect(() => tool.diff!(conflict), throwsA(isA<ToolFailure>()));
      expect(() => tool.execute(conflict), throwsA(isA<ToolFailure>()));
      expect(f.readAsStringSync(), 'Status: draft\n');
    }
    for (final content in ['', 'Status: ready\n']) {
      final redundant = {...args, 'content': content};
      expect(tool.diff!(redundant), tool.diff!(args));
      expect(tool.proposedVersion!(redundant), tool.proposedVersion!(args));
      expect(tool.execute(redundant)['replacements'], 1);
      expect(f.readAsStringSync(), 'Status: ready\n');
      expect(() => tool.execute(redundant), throwsA(isA<Conflict>()));
      f.writeAsStringSync('Status: draft\n');
    }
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
