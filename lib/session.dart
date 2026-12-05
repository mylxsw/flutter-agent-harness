import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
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

class SessionBusy implements Exception {
  @override
  String toString() => 'Session busy';
}

class SessionWriter implements EventLog {
  static final _claimed = <String>{};
  final String key;
  final String Function(String)? redact;
  final RandomAccessFile lock, journal;
  @override
  final String sessionId;
  @override
  int length;
  SessionWriter._(
    this.key,
    this.redact,
    this.lock,
    this.journal,
    this.sessionId,
    this.length,
  );
  static bool active(Directory dir) {
    if (_claimed.contains(dir.resolveSymbolicLinksSync())) return true;
    final file = File('${dir.path}/writer.lock');
    if (!file.existsSync()) return false;
    final lock = file.openSync();
    try {
      lock.lockSync(FileLock.shared);
      return false;
    } on FileSystemException {
      return true;
    } finally {
      lock.closeSync();
    }
  }

  static Future<SessionWriter> open(
    Directory dir, {
    String Function(String)? redact,
  }) async {
    final key = dir.resolveSymbolicLinksSync();
    if (!_claimed.add(key)) throw SessionBusy();
    RandomAccessFile? lock, journal;
    try {
      lock = File('$key/writer.lock').openSync(mode: FileMode.append);
      for (var retry = 0; ; retry++) {
        try {
          lock.lockSync(FileLock.exclusive);
          break;
        } on FileSystemException {
          if (retry == 5) throw SessionBusy();
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }
      final file = File('$key/events.jsonl');
      final rows = Session.history(dir).toList();
      for (var i = 0; i < rows.length; i++) {
        if (rows[i]['sequence'] != i + 1 ||
            rows[i]['sessionId'] != rows.first['sessionId'])
          throw FormatException('Corrupt journal at sequence ${i + 1}');
      }
      final bytes = file.readAsBytesSync();
      journal = file.openSync(mode: FileMode.append);
      final end = bytes.lastIndexOf(10) + 1;
      if (end < bytes.length) {
        journal.truncateSync(end);
        journal.setPositionSync(end);
        journal.flushSync();
      }
      return SessionWriter._(
        key,
        redact,
        lock,
        journal,
        rows.first['sessionId'] as String,
        rows.length,
      );
    } catch (_) {
      journal?.closeSync();
      lock?.closeSync();
      _claimed.remove(key);
      rethrow;
    }
  }

  @override
  void append(Json event) {
    Object? sanitized(Object? value) => switch (value) {
      String text => redact!(text),
      List items => items.map(sanitized).toList(),
      Map fields => {
        for (final entry in fields.entries)
          redact!(entry.key as String): sanitized(entry.value),
      },
      _ => value,
    };
    journal.writeStringSync(
      '${jsonEncode(redact == null ? event : sanitized(event))}\n',
    );
    journal.flushSync();
    length++;
  }

  Json record(Json data) {
    final event = {
      ...data,
      'schemaVersion': 1,
      'sessionId': sessionId,
      'sequence': length + 1,
    };
    append(event);
    return event;
  }

  void close() {
    try {
      journal.closeSync();
    } finally {
      lock.closeSync();
      _claimed.remove(key);
    }
  }
}

class SessionFeed {
  final Directory directory;
  SessionFeed(this.directory);
  Stream<String> lines({int after = 0, bool follow = false}) async* {
    final file = File('${directory.path}/events.jsonl');
    var offset = 0, sequence = 0;
    if (after < 0) throw FormatException('Cursor beyond history');
    do {
      final reader = file.openSync();
      try {
        reader.setPositionSync(offset);
        final bytes = reader.readSync(reader.lengthSync() - offset);
        var start = 0;
        for (var i = 0; i < bytes.length; i++) {
          if (bytes[i] != 10) continue;
          final line = utf8.decode(bytes.sublist(start, i + 1));
          if (jsonDecode(line)['sequence'] != ++sequence)
            throw FormatException('Corrupt sequence');
          offset += i + 1 - start;
          start = i + 1;
          if (sequence > after) yield line;
        }
      } finally {
        reader.closeSync();
      }
      if (after > sequence) throw FormatException('Cursor beyond history');
      if (follow) await Future<void>.delayed(const Duration(milliseconds: 50));
    } while (follow);
  }

  Stream<Json> events({int after = 0, bool follow = false}) =>
      lines(after: after, follow: follow).map((s) => jsonDecode(s) as Json);
}

class SessionStore {
  final Directory directory;
  SessionStore(this.directory);
  Directory create(Directory workspace) {
    final path = workspace.resolveSymbolicLinksSync();
    if (!Directory(path).existsSync())
      throw FormatException('Workspace must be a directory');
    var ancestor = directory.absolute;
    while (!ancestor.existsSync()) {
      if (ancestor.parent.path == ancestor.path)
        throw FormatException('Invalid store');
      ancestor = ancestor.parent;
    }
    final root = p.normalize(
      p.join(
        ancestor.resolveSymbolicLinksSync(),
        p.relative(directory.absolute.path, from: ancestor.path),
      ),
    );
    if (p.equals(root, path) || p.isWithin(path, root))
      throw FormatException('Choose a store outside the workspace');
    directory.createSync(recursive: true);
    final id = newId();
    final dir = Directory('$root/$id')..createSync();
    File('${dir.path}/events.jsonl').writeAsStringSync(
      '${jsonEncode({'schemaVersion': 1, 'sessionId': id, 'sequence': 1, 'type': 'sessionCreated', 'workspace': path})}\n',
      flush: true,
    );
    return dir;
  }

  List<Directory> list() {
    if (!directory.existsSync()) return [];
    File journal(Directory d) => File('${d.path}/events.jsonl');
    return directory
        .listSync(followLinks: false)
        .whereType<Directory>()
        .where((d) => journal(d).existsSync())
        .toList()
      ..sort(
        (a, b) => journal(
          b,
        ).lastModifiedSync().compareTo(journal(a).lastModifiedSync()),
      );
  }

  Directory resolveId(String id) {
    if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(id))
      throw FormatException('Invalid session ID');
    for (final d in list()) {
      if (Session.history(d).firstOrNull?['sessionId'] == id) return d;
    }
    throw StateError('Unknown session');
  }
}
