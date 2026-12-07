import 'dart:convert';

import 'credential_redaction.dart';
import 'runtime.dart' show Json;

final _scriptedCall = RegExp(r'^\s*mcp\s+call\s+\S+\s+\S+\s+');

/// Redact copies of call evidence, including nested response calls and
/// checkpoints. A checkpoint with redacted arguments must never dispatch.
Json redactMcpEvidence(
  Json event, {
  bool Function(String)? known,
  void Function(String)? found,
}) {
  Object? visit(Object? item, [String? field]) {
    if (item is Json) {
      final result = {
        for (final e in item.entries) e.key: visit(e.value, e.key),
      };
      final args = item['arguments'];
      if (item['name'] == 'mcp_invoke' &&
          args is Json &&
          args['arguments'] is Json) {
        final payload = redactCredentialPayload(
          args['arguments'],
          known: known,
          found: found,
        );
        if (jsonEncode(payload) != jsonEncode(args['arguments'])) {
          result['arguments'] = {...args, 'arguments': payload};
          result['argumentsRedacted'] = true;
        }
      }
      return result;
    }
    if (item is List) return item.map(visit).toList();
    if (item is String &&
        (field == 'text' || field == 'message' || field == 'content')) {
      final prefix = _scriptedCall.firstMatch(item);
      if (prefix == null) return item;
      final tail = item.substring(prefix.end);
      try {
        final payload = jsonDecode(tail);
        final safe = redactCredentialPayload(
          payload,
          known: known,
          found: found,
        );
        if (jsonEncode(safe) == jsonEncode(payload)) return item;
        return item.substring(0, prefix.end) + jsonEncode(safe);
      } on FormatException {
        return item.substring(0, prefix.end) + redactedCredential;
      }
    }
    return item;
  }

  return visit(event) as Json;
}
