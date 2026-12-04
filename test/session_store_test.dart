import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/session.dart';
import 'package:test/test.dart';

void main() {
  test('invalid nested store leaves the supplied workspace unchanged', () {
    final workspace = Directory.systemTemp.createTempSync();
    addTearDown(() => workspace.deleteSync(recursive: true));
    final store = SessionStore(Directory('${workspace.path}/new/store'));
    expect(() => store.create(workspace), throwsFormatException);
    expect(workspace.listSync(), isEmpty);
  });
  test(
    'writer claim, feed resubscription, partial bytes and invalid sequence',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/work')..createSync();
      final dir = SessionStore(Directory('${root.path}/store')).create(work);
      final writer = await SessionWriter.open(dir);
      try {
        await expectLater(SessionWriter.open(dir), throwsA(isA<SessionBusy>()));
        final feed = SessionFeed(dir);
        final pending = feed.events(after: 1, follow: true).first;
        writer.record({'type': 'sample'});
        expect((await pending)['sequence'], 2);
        writer.record({'type': 'next'});
        expect((await feed.events(after: 2).single)['sequence'], 3);
      } finally {
        writer.close();
      }
      final file = File('${dir.path}/events.jsonl');
      file.writeAsStringSync(
        '${jsonEncode({'sequence': 7})}\n',
        mode: FileMode.append,
      );
      final original = file.readAsBytesSync();
      await expectLater(SessionWriter.open(dir), throwsFormatException);
      await expectLater(
        SessionFeed(dir).events().drain<void>(),
        throwsFormatException,
      );
      expect(file.readAsBytesSync(), original);
    },
  );
}
