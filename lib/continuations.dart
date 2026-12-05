import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'runtime.dart';

class FileContinuations {
  final Directory session;
  final String Function(String)? redact;
  FileContinuations(this.session, {this.redact});
  File _file(String id) {
    if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(id))
      throw FormatException('Invalid attempt id');
    return File(p.join(session.path, 'continuations', '$id.json'));
  }

  Json save(String attempt, String adapter, Object data) {
    final encoded = jsonEncode(data);
    if (redact != null && redact!(encoded) != encoded)
      return {'adapter': adapter, 'dropped': 'credential'};
    final bytes = utf8.encode(encoded);
    if (bytes.length > 1024 * 1024)
      return {'adapter': adapter, 'bytes': bytes.length, 'dropped': 'tooLarge'};
    final file = _file(attempt);
    file.parent.createSync(recursive: true);
    final temp = File('${file.path}.${newId()}.tmp');
    try {
      temp.writeAsBytesSync(bytes, flush: true);
      temp.renameSync(file.path);
    } finally {
      if (temp.existsSync()) temp.deleteSync();
    }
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
    final file = _file(event['attemptId']);
    if (!file.existsSync() ||
        file.lengthSync() != ref['bytes'] ||
        file.lengthSync() > 1024 * 1024)
      return null;
    final bytes = file.readAsBytesSync();
    if (sha256.convert(bytes).toString() != ref['sha256']) return null;
    return {'adapter': adapter, 'data': jsonDecode(utf8.decode(bytes))};
  }
}
