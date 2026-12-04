import 'dart:io';
import 'package:flutter_agent_harness/workspace.dart';
import 'package:test/test.dart';

void main() {
  test('approval distinguishes removing and adding a final LF', () {
    final root = Directory.systemTemp.createTempSync();
    addTearDown(() => root.deleteSync(recursive: true));
    final file = File('${root.path}/note.txt');
    final ws = Workspace(root);
    for (final removing in [true, false]) {
      final old = removing ? 'status\n' : 'status',
          next = removing ? 'status' : 'status\n';
      file.writeAsStringSync(old);
      final read = ws.read({'path': 'note.txt'});
      expect(read['content'], old);
      final diff = ws.tools(writable: true)['edit_file']!.diff!({
        'path': 'note.txt',
        'expectedVersion': read['version'],
        'content': next,
      });
      const marker = r'\ No newline at end of file';
      expect(
        diff.split('\n').skip(3),
        removing
            ? ['-status', '+status', marker]
            : ['-status', marker, '+status'],
      );
    }
  });
}
