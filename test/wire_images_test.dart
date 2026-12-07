import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/durable.dart';
import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/image_wire.dart' show imageFixturePng;

void main() {
  test(
    'local images survive restart and participate in request identity',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final workspace = Directory(p.join(root.path, 'work'))..createSync();
      final stored = SessionStore(
        Directory(p.join(root.path, 'store')),
      ).create(workspace);
      final screenshot = File(p.join(workspace.path, 'screenshot.png'))
        ..writeAsBytesSync(base64Decode(imageFixturePng));
      final image = await ImageContent.fromFile(screenshot);
      expect(image.toJson(), {
        'type': 'image',
        'mimeType': 'image/png',
        'data': imageFixturePng,
      });
      Future<Reply> model(List<Json> history, Map<String, Json> _) async {
        final first = history.firstWhere((m) => m['text'] == 'Describe this');
        expect(imageBlocks(first), [image.toJson()]);
        return Reply.answer('A pixel');
      }

      final first = await DurableSession(stored).submit(
        'first',
        'Describe this',
        model,
        (_) async => false,
        images: [image],
      );
      expect(first.code, 0);
      await screenshot.delete();
      final reopened = DurableSession(stored);
      final duplicate = await reopened.submit(
        'first',
        'Describe this',
        model,
        (_) async => false,
        images: [image],
      );
      expect(duplicate.duplicate, true);
      await expectLater(
        reopened.submit('first', 'Describe this', model, (_) async => false),
        throwsFormatException,
      );
      final followup = await reopened.submit(
        'second',
        'Describe it again',
        model,
        (_) async => false,
      );
      expect(followup.answer, 'A pixel');
    },
  );

  test('image loading rejects unsupported formats and missing files', () async {
    final root = Directory.systemTemp.createTempSync();
    addTearDown(() => root.deleteSync(recursive: true));
    final file = File(p.join(root.path, 'image.png'));
    await expectLater(ImageContent.fromFile(file), throwsFormatException);
    file.writeAsStringSync('not a PNG');
    await expectLater(ImageContent.fromFile(file), throwsFormatException);
    expect(() => ImageContent('image/png', []), throwsFormatException);
  });
}
