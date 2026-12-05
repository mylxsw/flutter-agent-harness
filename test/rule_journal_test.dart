import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/rules.dart';
import 'package:test/test.dart';

void main() {
  test(
    'a malformed committed deny fails closed, an interrupted tail is repaired',
    () {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final workspace = Directory('${root.path}/w')..createSync();
      final store = RuleStore(
        Directory('${root.path}/p'),
        workspace.resolveSymbolicLinksSync(),
      );
      final rule = {
        'effect': 'deny',
        'scope': {'kind': 'any'},
      };
      store.add(rule, 'add');
      store.file.writeAsStringSync('{"type":', mode: FileMode.append);
      final id = store.list().single['ruleId'];
      store.revoke(id, 'rev');
      expect(store.history().map((e) => e['sequence']), [1, 2]);
      store.file.writeAsStringSync(
        '${jsonEncode({
          'sequence': 3,
          'type': 'ruleAdded',
          'effect': 'deny',
          'scope': {'kind': 'broken'},
        })}\n',
        mode: FileMode.append,
      );
      expect(store.list, throwsFormatException);
    },
  );
}
