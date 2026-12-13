import 'dart:convert';

import 'credential_redaction.dart';
import 'runtime.dart' show Json;

final _mcpToolId = RegExp(
  r'^mcp:[a-z0-9][a-z0-9_-]{0,47}:[A-Za-z0-9_.-]{1,96}$',
);
final _mcpRevision = RegExp(r'^[a-f0-9]{64}\.[a-f0-9]{64}$');

bool isMcpInvocation(Object? name) =>
    name == 'mcp_invoke' || name is String && name.startsWith('mcp__');

/// Redact copies of call evidence, including nested response calls and
/// checkpoints. A checkpoint with redacted arguments must never dispatch.
Json redactMcpEvidence(
  Json event, {
  bool Function(String)? known,
  bool Function(Object?)? knownScalar,
  void Function(String)? found,
}) {
  Object? visit(Object? item) {
    if (item is Json) {
      final result = {for (final e in item.entries) e.key: visit(e.value)};
      if (!isMcpInvocation(item['name'])) return result;
      final error = item['argumentsError'];
      if (error is Json) result['argumentsError'] = {'code': error['code']};
      final args = item['arguments'];
      if (args is Json) {
        // Only canonical routing data can bypass credential-payload masking.
        // A malformed field cannot be replayed in place of the original.
        final routes = <String, Object?>{
          if (item['name'] == 'mcp_invoke' && args.containsKey('id'))
            'id':
                args['id'] is String &&
                    _mcpToolId.hasMatch(args['id']) &&
                    known?.call(args['id']) != true
                ? args['id']
                : redactedCredential,
          if (item['name'] == 'mcp_invoke' && args.containsKey('revision'))
            'revision':
                args['revision'] is String &&
                    _mcpRevision.hasMatch(args['revision']) &&
                    known?.call(args['revision']) != true
                ? args['revision']
                : redactedCredential,
        };
        final payload = {
          for (final e in args.entries)
            if (!routes.containsKey(e.key)) e.key: e.value,
        };
        final safe = redactCredentialPayload(
          payload,
          known: known,
          knownScalar: knownScalar,
          found: found,
        );
        if (jsonEncode(payload) != jsonEncode(safe) ||
            routes.entries.any((entry) => entry.value != args[entry.key])) {
          result['arguments'] = {...routes, ...safe as Json};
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

/// Mask a detached event, keeping routing IDs, status fields and checkpoint
/// structure intact. A redacted checkpoint cannot supply executable arguments.
void maskToolEvidence(
  Json event,
  Set<String> secrets, {
  String Function(String)? redact,
  required bool Function(Object?) knownScalar,
}) {
  String mask(String text) =>
      maskKnownCredentials(redact?.call(text) ?? text, secrets);
  Object? payload(Object? value) => switch (value) {
    String text => mask(text),
    List items => items.map(payload).toList(),
    Json fields => {
      for (final e in fields.entries) mask(e.key): payload(e.value),
    },
    _ when knownScalar(value) => redactedCredential,
    _ => value,
  };

  void visit(Object? item) {
    if (item is List) {
      item.forEach(visit);
    } else if (item is Json) {
      for (final key in item.keys.toList()) {
        final value = item[key];
        switch (key) {
          case 'arguments':
            final masked = payload(value);
            if (jsonEncode(value) != jsonEncode(masked))
              item['argumentsRedacted'] = true;
            item[key] = masked;
          case 'result' ||
              'diff' ||
              'preview' ||
              'hookModifiedArguments' ||
              'argumentsError' ||
              'resource' ||
              'offeredScope' ||
              'scope' ||
              'target' ||
              'launchPreview' ||
              'deciding' ||
              'matches' ||
              'reasons' ||
              'detail' ||
              'command' ||
              'remainingEditPaths' ||
              'question' ||
              'options' ||
              'prompt':
            item[key] = payload(value);
          case 'checkpoint' ||
              'next' ||
              'remainingCalls' ||
              'calls' ||
              'taskWait':
            visit(value);
        }
      }
    }
  }

  visit(event);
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
    knownScalar: (value) => matchesCredentialScalar(value, values),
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
    _ when matchesCredentialScalar(value, values) => redactedCredential,
    _ => value,
  };
  return visit(safe) as Json;
}
