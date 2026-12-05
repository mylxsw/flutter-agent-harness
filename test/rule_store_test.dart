import 'dart:io';
import 'package:flutter_agent_harness/rules.dart';
import 'package:test/test.dart';

void main() {
  test(
    'the public store rejects unbounded grants before creating a journal',
    () {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/w')..createSync();
      final store = RuleStore(
        Directory('${root.path}/s'),
        work.resolveSymbolicLinksSync(),
      );
      for (final scope in [
        {'kind': 'any'},
        {'kind': 'path', 'match': 'prefix', 'path': '../'},
        {
          'kind': 'command',
          'executable': 'sh',
          'argsPrefix': ['-c'],
          'resolved': '/bin/sh',
          'cwd': '.',
        },
      ]) {
        expect(
          () => store.add({
            'effect': 'allow',
            'tool': 'run_command',
            'role': 'coding',
            'toolMajor': 1,
            'scope': scope,
          }, 'r'),
          throwsFormatException,
        );
      }
      expect(store.file.existsSync(), false);
    },
  );
}
