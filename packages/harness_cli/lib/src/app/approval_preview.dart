import 'dart:convert';

import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/credential_redaction.dart';

import 'package:flutter_agent_harness/mcp_evidence.dart';
import 'text_width.dart';

const _redacted = '[redacted]';
const _omitted = '[omitted]';
final _simpleName = RegExp(r'^[A-Za-z_][A-Za-z0-9_-]*$');
final _terminalControls = RegExp(
  r'[\x7f-\x9f\u061c\u200b-\u200f\u2028-\u202e\u2060-\u206f\ufeff]',
);
String _literal(Object? value) => jsonEncode(value).replaceAllMapped(
  _terminalControls,
  (match) => r'\u' + match[0]!.codeUnitAt(0).toRadixString(16).padLeft(4, '0'),
);

/// A bounded display of the actual pending payload. The approval request
/// and the values sent to the server are never changed by this view.
List<String>? mcpApprovalPreview(
  Json request,
  String Function(String) redact, {
  bool Function(Object?)? knownScalar,
  int maxLines = 12,
  int width = 100,
}) {
  final launch = request['name'] == 'mcp_discover';
  final arguments = request['arguments'];
  final payload = switch (request['name']) {
    'mcp_discover' => request['launchPreview'],
    'mcp_invoke' when arguments is Json => arguments['arguments'],
    final name when isMcpInvocation(name) => arguments,
    _ => null,
  };
  if (!launch && !isMcpInvocation(request['name'])) return null;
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
      final credentialPair = !launch && isCredentialPair(value);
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
          if (isCredentialName(name) ||
              (credentialPair && isCredentialPairValue(name))) {
            add(field, _redacted);
          } else {
            visit(field, entry.value, depth + 1);
          }
        }
        if (overflow) break;
      }
    } else if (value is List && value.isNotEmpty) {
      final credentialPair = !launch && isCredentialTuple(value);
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
        final String text => redact(text) != text || isCredentialText(text),
        _ => knownScalar?.call(value) == true || redact(rendered) != rendered,
      };
      add(path, sensitive ? _redacted : rendered);
    }
  }

  visit('', payload, 0);
  if (overflow)
    lines[lines.length - 1] = fitCells('[omitted: more fields]', width);
  return lines;
}

String resourceLabel(Map resource) {
  if (resource['path'] is String) return resource['path'];
  if (resource['kind'] == 'shell') {
    final command = _literal(resource['command']);
    return resource['cwd'] == '.'
        ? command
        : '$command (cwd ${_literal(resource['cwd'])})';
  }
  if (resource['kind'] == 'capability' && resource['id'] is String) {
    return resource['id'];
  }
  final args = [
    resource['resolved'] ?? resource['executable'],
    ...(resource['argsPrefix'] ?? []),
  ].whereType<String>();
  final command = args
      .map(
        (arg) => RegExp(r'^[a-zA-Z0-9_./:=+-]+$').hasMatch(arg)
            ? arg
            : jsonEncode(arg),
      )
      .join(' ');
  return resource['cwd'] == null || resource['cwd'] == '.'
      ? command
      : '$command (cwd ${resource['cwd']})';
}
