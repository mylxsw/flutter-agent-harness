import 'dart:convert';
import 'dart:math' as math;

/// Holds an incomplete credential across chunk boundaries.
class StreamRedactor {
  final List<String> secrets;
  String _tail = '';
  StreamRedactor(Iterable<String> values)
    : secrets = values.where((s) => s.isNotEmpty).toList()
        ..sort((a, b) => b.length.compareTo(a.length));
  String add(String chunk) {
    var text = _tail + chunk;
    for (final secret in secrets) {
      text = text.replaceAll(secret, '[redacted]');
    }
    var boundary = text.length;
    for (final secret in secrets) {
      for (var n = math.min(secret.length - 1, text.length); n > 0; n--) {
        if (text.endsWith(secret.substring(0, n))) {
          boundary = math.min(boundary, text.length - n);
          break;
        }
      }
    }
    _tail = text.substring(boundary);
    return text.substring(0, boundary);
  }

  String flush() {
    final text = _tail;
    _tail = '';
    return text;
  }
}

/// Latin-1 provides a lossless byte-to-code-unit mapping, even for binary output.
Stream<List<int>> redactCommandOutput(
  Stream<List<int>> stream,
  Iterable<String> secrets,
) async* {
  final redactor = StreamRedactor(
    secrets.map((s) => latin1.decode(utf8.encode(s))),
  );
  await for (final bytes in stream) {
    final safe = redactor.add(latin1.decode(bytes));
    if (safe.isNotEmpty) yield latin1.encode(safe);
  }
  final tail = redactor.flush();
  if (tail.isNotEmpty) yield latin1.encode(tail);
}
