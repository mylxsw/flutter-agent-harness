import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'runtime.dart';

abstract class Continuations {
  final String Function(String)? redact;
  Continuations(this.redact);
  void store(String attempt, List<int> bytes);
  List<int>? load(String attempt, int size);

  bool _protected(Object? value) => switch (value) {
    String text => redact!(text) != text,
    List items => items.any(_protected),
    Map fields => fields.keys.any(_protected) || fields.values.any(_protected),
    _ => false,
  };

  Json save(String attempt, String adapter, Object data) {
    final encoded = jsonEncode(data);
    if (redact != null && (_protected(data) || redact!(encoded) != encoded))
      return {'adapter': adapter, 'dropped': 'credential'};
    final bytes = utf8.encode(encoded);
    if (bytes.length > 1024 * 1024)
      return {'adapter': adapter, 'bytes': bytes.length, 'dropped': 'tooLarge'};
    store(attempt, bytes);
    return {
      'adapter': adapter,
      'format': 1,
      'bytes': bytes.length,
      'sha256': sha256.convert(bytes).toString(),
    };
  }

  Json? read(Json event, String? adapter) {
    final ref = event['continuation'];
    if (ref == null || ref['format'] != 1 || ref['adapter'] != adapter)
      return null;
    if (ref['bytes'] is! int || ref['bytes'] < 0 || ref['bytes'] > 1024 * 1024)
      return null;
    return decode(ref, load(event['attemptId'], ref['bytes']));
  }

  static Json? decode(Json ref, List<int>? bytes) {
    if (bytes == null ||
        bytes.length != ref['bytes'] ||
        bytes.length > 1024 * 1024)
      return null;
    if (sha256.convert(bytes).toString() != ref['sha256']) return null;
    return {'adapter': ref['adapter'], 'data': jsonDecode(utf8.decode(bytes))};
  }
}

class FileContinuations extends Continuations {
  final Directory session;
  FileContinuations(this.session, {String Function(String)? redact})
    : super(redact);
  File _file(String id) {
    if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(id))
      throw FormatException('Invalid attempt id');
    return File(p.join(session.path, 'continuations', '$id.json'));
  }

  @override
  void store(String attempt, List<int> bytes) {
    final file = _file(attempt);
    file.parent.createSync(recursive: true);
    final temp = File('${file.path}.${newId()}.tmp');
    try {
      temp.writeAsBytesSync(bytes, flush: true);
      temp.renameSync(file.path);
    } finally {
      if (temp.existsSync()) temp.deleteSync();
    }
  }

  @override
  List<int>? load(String attempt, int size) {
    final file = _file(attempt);
    if (!file.existsSync() ||
        file.lengthSync() != size ||
        file.lengthSync() > 1024 * 1024)
      return null;
    return file.readAsBytesSync();
  }
}
