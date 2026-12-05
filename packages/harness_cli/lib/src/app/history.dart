import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// Command history is shared by terminals attached to the same workspace.
class PromptHistory {
  final File file;
  PromptHistory(Directory store, Directory workspace)
    : file = File(
        p.join(
          store.path,
          'history',
          '${sha256.convert(utf8.encode(workspace.path))}.jsonl',
        ),
      );

  List<String> read() {
    if (!file.existsSync()) return [];
    final entries = <String>[];
    for (final line in file.readAsLinesSync()) {
      try {
        final value = jsonDecode(line);
        if (value is String) entries.add(value);
      } on FormatException {
        continue;
      }
    }
    return entries;
  }

  void add(String message) {
    file.parent.createSync(recursive: true);
    final lock = File('${file.path}.lock').openSync(mode: FileMode.append);
    try {
      lock.lockSync(FileLock.blockingExclusive);
      final entries = read();
      if (entries.length < 500) {
        file.writeAsStringSync(
          '${jsonEncode(message)}\n',
          mode: FileMode.append,
          flush: true,
        );
      } else {
        final replacement = File('${file.path}.tmp');
        replacement.writeAsStringSync(
          [
                ...entries.skip(entries.length - 499),
                message,
              ].map(jsonEncode).join('\n') +
              '\n',
          flush: true,
        );
        replacement.renameSync(file.path);
      }
    } finally {
      lock.closeSync();
    }
  }
}
