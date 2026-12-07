import 'dart:io';

import 'package:harness_cli/src/app/project_memory.dart';
import 'package:harness_cli/src/app/workspace_info.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory temp, project, subdir, store;

  setUp(() {
    temp = Directory(
      Directory.systemTemp.createTempSync().resolveSymbolicLinksSync(),
    );
    project = Directory(p.join(temp.path, 'repo'));
    subdir = Directory(p.join(project.path, 'sub'))
      ..createSync(recursive: true);
    store = Directory(p.join(temp.path, 'store'));
    Directory(p.join(project.path, '.git')).createSync();
  });

  tearDown(() => temp.deleteSync(recursive: true));

  test('subdirectories share memory and linked worktrees are isolated', () {
    final linked = Directory(p.join(temp.path, 'linked'))..createSync();
    File(p.join(linked.path, '.git')).writeAsStringSync('gitdir: fixture\n');
    final first = ProjectMemory(store, projectRoot(subdir));
    final same = ProjectMemory(store, projectRoot(project));
    final other = ProjectMemory(store, projectRoot(linked));

    expect(first.read(), isNull);
    first.forEditing().writeAsStringSync('remember-me\n');
    expect(same.file.path, first.file.path);
    expect(same.read(), 'remember-me');
    expect(other.read(), isNull);
    expect(other.file.path, isNot(first.file.path));

    first.file.deleteSync();
    expect(same.read(), isNull);
    expect(projectRoot(temp).path, temp.path);
  });

  test('an invalid, oversized or project-controlled file fails closed', () {
    final memory = ProjectMemory(store, projectRoot(subdir));
    final file = memory.forEditing()..writeAsBytesSync([255]);
    expect(memory.read, throwsFormatException);
    file.writeAsStringSync('a' * (64 * 1024 + 1));
    expect(memory.read, throwsFormatException);
    expect(
      ProjectMemory(Directory(p.join(project.path, 'store')), project).read,
      throwsFormatException,
    );
  });

  test(
    'a link in the project memory directory cannot redirect reads or edits',
    () {
      final target = File(p.join(temp.path, 'target'))
        ..writeAsStringSync('other');
      final memory = ProjectMemory(store, project);
      final file = memory.forEditing()..deleteSync();
      Link(file.path).createSync(target.path);
      expect(memory.read, throwsFormatException);
      expect(memory.forEditing, throwsFormatException);
      expect(target.readAsStringSync(), 'other');
    },
    skip: Platform.isWindows
        ? 'Creation of symlinks requires host permissions'
        : false,
  );

  test('editor argv supports quoting and retains Windows path separators', () {
    expect(
      editorArguments({
        'VISUAL': r'"C:\Editor Suite\editor.exe" --wait',
        'EDITOR': 'ignored',
      }, 'windows'),
      [r'C:\Editor Suite\editor.exe', '--wait'],
    );
    expect(editorArguments({}, 'macos'), ['vi']);
    expect(
      () => editorArguments({'EDITOR': "'bad"}, 'linux'),
      throwsFormatException,
    );
  });
}
