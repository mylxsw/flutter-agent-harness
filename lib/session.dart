import 'dart:convert';
import 'dart:io';
import 'runtime.dart';

class Session implements EventLog {
  final File file;
  @override
  final String sessionId = newId();
  @override
  int length = 0;
  Session.start(Directory dir) : file = File('${dir.path}/events.jsonl') {
    file.createSync(exclusive: true);
  }
  @override
  void append(Json event) {
    file.writeAsStringSync(
      '${jsonEncode(event)}\n',
      mode: FileMode.append,
      flush: true,
    );
    length++;
  }

  static Iterable<Json> history(Directory dir) sync* {
    final bytes = File('${dir.path}/events.jsonl').readAsBytesSync();
    // Newline commits the record. A crash can leave a partial UTF-8 tail.
    final end = bytes.lastIndexOf(10);
    for (final line in const LineSplitter().convert(
      utf8.decode(bytes.sublist(0, end + 1)),
    )) {
      yield jsonDecode(line) as Json;
    }
  }
}
