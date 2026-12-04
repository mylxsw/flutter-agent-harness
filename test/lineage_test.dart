import 'dart:io';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:test/test.dart';

void main() {
  test('journal preserves optional run lineage across reopening', () async {
    final dir = Directory.systemTemp.createTempSync();
    addTearDown(() => dir.deleteSync(recursive: true));
    final log = Session.start(dir);
    Future<Reply> answer(_, _) async => Reply.answer('Done');
    await Run(log: log, model: answer).execute('Root');
    final root = Session.history(dir).first;
    expect(root.containsKey('parentRunId'), isFalse);
    await Run(
      log: log,
      model: answer,
      parentRunId: root['runId'],
    ).execute('Child');
    final child = Session.history(
      dir,
    ).where((e) => e['runId'] != root['runId']);
    expect(child, isNotEmpty);
    expect(child.every((e) => e['parentRunId'] == root['runId']), isTrue);
  });
}
