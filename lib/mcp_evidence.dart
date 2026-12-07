import 'dart:convert';

import 'credential_redaction.dart';
import 'runtime.dart' show Json;

/// Redact copies of call evidence, including nested response calls and
/// checkpoints. A checkpoint with redacted arguments must never dispatch.
Json redactMcpEvidence(
  Json event, {
  bool Function(String)? known,
  void Function(String)? found,
}) {
  Object? visit(Object? item) {
    if (item is Json) {
      final result = {for (final e in item.entries) e.key: visit(e.value)};
      if (item['name'] != 'mcp_invoke') return result;
      final error = item['argumentsError'];
      if (error is Json) result['argumentsError'] = {'code': error['code']};
      final args = item['arguments'];
      if (args is Json) {
        // Keep routing and revision identity intact. Everything else is
        // evidence, even for a request that fails schema validation.
        final payload = {
          for (final e in args.entries)
            if (e.key != 'id' && e.key != 'revision') e.key: e.value,
        };
        final safe = redactCredentialPayload(
          payload,
          known: known,
          found: found,
        );
        if (jsonEncode(payload) != jsonEncode(safe)) {
          result['arguments'] = {
            if (args.containsKey('id')) 'id': args['id'],
            if (args.containsKey('revision')) 'revision': args['revision'],
            ...safe as Json,
          };
          result['argumentsRedacted'] = true;
        }
      }
      return result;
    }
    if (item is List) return item.map(visit).toList();
    return item;
  }

  return visit(event) as Json;
}

/// Apply known values to prose and keys in a detached compaction document.
Json protectMcpCompaction(
  Json document,
  Iterable<String> credentials, {
  String Function(String)? redact,
  void Function(String)? found,
}) {
  final values = credentials.where((value) => value.isNotEmpty).toSet();
  final safe = redactMcpEvidence(
    document,
    known: (value) =>
        values.any(value.contains) || (redact?.call(value) ?? value) != value,
    found: (secret) {
      values.add(secret);
      found?.call(secret);
    },
  );
  String mask(String text) =>
      maskKnownCredentials(redact?.call(text) ?? text, values);
  Object? visit(Object? value, [int depth = 0]) => switch (value) {
    String text => mask(text),
    List items => [for (final item in items) visit(item, depth + 1)],
    Json fields => {
      for (final entry in fields.entries)
        (depth < 2 ? entry.key : mask(entry.key)): visit(
          entry.value,
          depth + 1,
        ),
    },
    _ => value,
  };
  return visit(safe) as Json;
}
