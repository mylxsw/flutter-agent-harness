import 'dart:convert';
import 'package:flutter_agent_harness/credential_redaction.dart';

export 'package:flutter_agent_harness/credential_redaction.dart'
    show StreamRedactor;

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
