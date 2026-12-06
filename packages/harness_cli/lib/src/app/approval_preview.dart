import 'dart:convert';

import 'package:flutter_agent_harness/runtime.dart';

import 'text_width.dart';

const _redacted = '[redacted]';
const _omitted = '[omitted]';
final _simpleName = RegExp(r'^[A-Za-z_][A-Za-z0-9_-]*$');
final _terminalControls = RegExp(
  r'[\x7f-\x9f\u061c\u200b-\u200f\u2028-\u202e\u2060-\u206f\ufeff]',
);
final _credentialName = RegExp(
  r'password|passwd|passphrase|secret|token|credential|apikey|accesskey|'
  r'authorization|authentication|cookie|privatekey|sessionid|signature',
);
final _credentialText = RegExp(
  r'(?:^\s*|\b(?:proxy-)?authorization\s*:\s*)(?:bearer|basic)\s+\S+'
  r'|^\s*(?:authorization|proxy-authorization|x-api-key|x-auth-token|cookie|set-cookie)\s*:'
  r'|://[^/\s@]+:[^/\s@]+@'
  r'|[?&](?:access_token|api_key|password|secret|signature)=',
  caseSensitive: false,
);

String _normalizedName(String name) =>
    name.toLowerCase().replaceAll(RegExp('[^a-z0-9]'), '');

bool _sensitiveName(String name) {
  final normalized = _normalizedName(name);
  return _credentialName.hasMatch(normalized) ||
      const {
        'auth',
        'pwd',
        'pin',
        'passcode',
        'key',
        'ssn',
        'cvv',
      }.contains(normalized);
}

String _literal(Object? value) => jsonEncode(value).replaceAllMapped(
  _terminalControls,
  (match) => r'\u' + match[0]!.codeUnitAt(0).toRadixString(16).padLeft(4, '0'),
);

/// A bounded display of the actual pending payload. The approval request
/// and the values sent to the server are never changed by this view.
List<String>? mcpApprovalPreview(
  Json request,
  String Function(String) redact, {
  int maxLines = 12,
  int width = 100,
}) {
  final launch = request['name'] == 'mcp_discover';
  final arguments = request['arguments'];
  final payload = switch (request['name']) {
    'mcp_discover' => request['launchPreview'],
    'mcp_invoke' when arguments is Json => arguments['arguments'],
    _ => null,
  };
  if (!launch && request['name'] != 'mcp_invoke') return null;
  if (payload is! Json)
    return [fitCells('[omitted: unavailable details]', width)];
  if (payload.isEmpty) return [fitCells('{}', width)];
  if (maxLines <= 0) return [fitCells('[omitted: more fields]', width)];

  final lines = <String>[];
  var overflow = false;
  void add(String path, String value) {
    if (lines.length >= maxLines) {
      overflow = true;
      return;
    }
    final row = '$path = $value';
    if (cells(row) <= width) {
      lines.add(row);
    } else {
      final fallback = '$path = $_omitted';
      lines.add(
        cells(fallback) <= width
            ? fallback
            : fitCells('[omitted: field too wide]', width),
      );
    }
  }

  void visit(String path, Object? value, int depth) {
    if (depth >= 5) {
      add(path, _omitted);
    } else if (value is Map && value.isNotEmpty) {
      final credentialPair =
          !launch &&
          value.entries.any(
            (entry) =>
                entry.key is String &&
                const {
                  'name',
                  'key',
                  'header',
                  'headername',
                }.contains(_normalizedName(entry.key as String)) &&
                entry.value is String &&
                (entry.value as String).length <= 64 &&
                _sensitiveName(entry.value as String),
          );
      for (final entry in value.entries) {
        final name = entry.key;
        if (name is! String || name.length > 64) {
          add(
            path.isEmpty ? '[omitted name]' : '$path[omitted name]',
            _omitted,
          );
        } else if (redact(name) != name) {
          add(
            path.isEmpty ? '[redacted name]' : '$path[redacted name]',
            _redacted,
          );
        } else {
          final field = _simpleName.hasMatch(name)
              ? (path.isEmpty ? name : '$path.$name')
              : '$path[${_literal(name)}]';
          if (_sensitiveName(name) ||
              credentialPair &&
                  const {
                    'value',
                    'values',
                    'headervalue',
                    'headervalues',
                  }.contains(_normalizedName(name))) {
            add(field, _redacted);
          } else {
            visit(field, entry.value, depth + 1);
          }
        }
        if (overflow) break;
      }
    } else if (value is List && value.isNotEmpty) {
      final credentialPair =
          !launch &&
          value.length > 1 &&
          value.first is String &&
          (value.first as String).length <= 64 &&
          _simpleName.hasMatch(value.first as String) &&
          _sensitiveName(value.first as String);
      for (final (index, item) in value.indexed) {
        if (credentialPair && index > 0) {
          add('$path[$index]', _redacted);
        } else {
          visit('$path[$index]', item, depth + 1);
        }
        if (overflow) break;
      }
    } else if (launch && (value == _redacted || value == _omitted)) {
      add(path, value as String);
    } else if (value is String && value.length > 192) {
      // Skip oversized values in full, so truncation cannot expose a secret
      // before it has been recognized.
      add(path, _omitted);
    } else {
      final rendered = _literal(value);
      final sensitive = switch (value) {
        final String text =>
          redact(text) != text || _credentialText.hasMatch(text),
        _ => redact(rendered) != rendered,
      };
      add(path, sensitive ? _redacted : rendered);
    }
  }

  visit('', payload, 0);
  if (overflow)
    lines[lines.length - 1] = fitCells('[omitted: more fields]', width);
  return lines;
}
