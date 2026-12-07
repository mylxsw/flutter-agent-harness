import 'dart:convert';

import '../../policy_host.dart' show digest;
import '../../runtime.dart';
import 'mcp_transport.dart';

final _toolName = RegExp(r'^[A-Za-z0-9_.-]{1,96}$');

Future<Map<String, Json>> mcpCatalog(
  McpTransport client,
  String source,
  String launchRevision,
  Set<String> reserved,
) async {
  final catalog = <String, Json>{};
  final cursors = <String>{};
  String? cursor;
  var expandedBytes = 0;
  do {
    final result = await client.request('tools/list', {
      if (cursor != null) 'cursor': cursor,
    });
    final tools = result['tools'];
    if (tools is! List || catalog.length + tools.length > 64) {
      throw ToolFailure('mcpInvalidCatalog');
    }
    for (final tool in tools) {
      if (tool is! Json ||
          tool['name'] is! String ||
          !_toolName.hasMatch(tool['name']) ||
          (tool['description'] != null && tool['description'] is! String)) {
        throw ToolFailure('mcpInvalidCatalog');
      }
      final name = tool['name'] as String;
      final id = '$source:$name';
      if (catalog.containsKey(id) || reserved.contains(name.toLowerCase())) {
        throw ToolFailure('capabilityCollision');
      }
      final description = tool['description'] as String? ?? '';
      if (description.length > 2000) throw ToolFailure('mcpInvalidCatalog');
      final schema = normalizeMcpSchema(tool['inputSchema']);
      final meta = {
        'name': name,
        'description': description,
        'inputSchema': schema,
      };
      expandedBytes += utf8.encode(jsonEncode(meta)).length;
      if (expandedBytes > mcpTrafficLimit)
        throw ToolFailure('mcpMessageTooLarge');
      catalog[id] = {
        ...meta,
        'id': id,
        'effect': 'exec',
        'revision':
            '$launchRevision.${digest({...meta, 'inputSchema': tool['inputSchema']})}',
      };
    }
    final next = result['nextCursor'];
    if (next != null &&
        (next is! String ||
            next.length > 512 ||
            cursors.length >= 8 ||
            !cursors.add(next))) {
      throw ToolFailure('mcpInvalidCatalog');
    }
    cursor = next as String?;
  } while (cursor != null);
  return catalog;
}

/// Expand only local definitions and cap the expanded tree as references can
/// reuse the same definition exponentially. Defaults and formats are annotations.
Json normalizeMcpSchema(Object? raw) {
  Never invalid() => throw ToolFailure('mcpInvalidCatalog');
  if (raw is! Json) invalid();
  final defs = raw[r'$defs'];
  if (defs != null && defs is! Json) invalid();
  var remaining = mcpFrameLimit, nodes = 0;
  Json visit(Object? value, int depth) {
    if (value is! Json || depth > 12 || ++nodes > 2048) invalid();
    final node = Json.from(value)
      ..remove('default')
      ..remove('format');
    if (depth == 0) node.remove(r'$defs');
    if (node.containsKey(r'$ref')) {
      final ref = node.remove(r'$ref');
      if (node.isNotEmpty ||
          ref is! String ||
          !ref.startsWith(r'#/$defs/') ||
          defs is! Json)
        invalid();
      final key = ref.substring(8).replaceAll('~1', '/').replaceAll('~0', '~');
      return visit(defs[key], depth + 1);
    }
    if (node.containsKey('const')) {
      if (node.containsKey('enum')) invalid();
      node['enum'] = [node.remove('const')];
    }
    if (node.containsKey('anyOf') && node.containsKey('oneOf')) invalid();
    for (final key in ['anyOf', 'oneOf']) {
      if (!node.containsKey(key)) continue;
      final branches = node[key];
      if (branches is! List || branches.isEmpty || branches.length > 32)
        invalid();
      node[key] = [for (final b in branches) visit(b, depth + 1)];
    }
    if (node['properties'] case final Json props) {
      node['properties'] = {
        for (final e in props.entries) e.key: visit(e.value, depth + 1),
      };
    }
    for (final key in ['items', 'additionalProperties']) {
      if (node[key] is Json) node[key] = visit(node[key], depth + 1);
    }
    remaining -= utf8
        .encode(
          jsonEncode({
            for (final e in node.entries)
              if (![
                'properties',
                'anyOf',
                'oneOf',
                'items',
                'additionalProperties',
              ].contains(e.key))
                e.key: e.value,
            if (node['properties'] is Json)
              'keys': (node['properties'] as Json).keys.toList(),
          }),
        )
        .length;
    if (remaining < 0) invalid();
    return node;
  }

  final result = visit(raw, 0);
  if (!_schema(result, root: true)) invalid();
  return result;
}

/// Providers commonly accept anyOf. Advertise the alternatives while retaining
/// the exact oneOf exclusivity check in the dispatch schema.
Json mcpModelSchema(Json schema) => {
  for (final entry in schema.entries)
    (entry.key == 'oneOf' ? 'anyOf' : entry.key): switch (entry.key) {
      'properties' => {
        for (final e in (entry.value as Json).entries)
          e.key: mcpModelSchema(e.value),
      },
      'oneOf' || 'anyOf' => [
        for (final branch in entry.value as List) mcpModelSchema(branch),
      ],
      'items' || 'additionalProperties' when entry.value is Json =>
        mcpModelSchema(entry.value),
      _ => entry.value,
    },
};

// The runtime validates this JSON Schema subset. Reject other assertions
// rather than advertising constraints the host cannot enforce.
bool _schema(Object? raw, {int depth = 0, bool root = false}) {
  if (raw is! Json ||
      depth > 12 ||
      raw.keys.any(
        (key) => !{
          'anyOf',
          'oneOf',
          'type',
          'description',
          'title',
          'properties',
          'required',
          'items',
          'enum',
          'minimum',
          'maximum',
          'minItems',
          'maxItems',
          'additionalProperties',
          '\$schema',
        }.contains(key),
      ))
    return false;
  for (final key in ['anyOf', 'oneOf']) {
    if (raw[key] is List &&
        !(raw[key] as List).every((b) => _schema(b, depth: depth + 1)))
      return false;
  }
  final type = raw['type'];
  if ((root && type != 'object') ||
      (type != null &&
          !{
            'object',
            'array',
            'string',
            'integer',
            'number',
            'boolean',
            'null',
          }.contains(type))) {
    return false;
  }
  for (final key in ['description', 'title', '\$schema']) {
    if (raw[key] != null && raw[key] is! String) return false;
  }
  for (final key in ['minimum', 'maximum']) {
    if (raw.containsKey(key) && raw[key] is! num) return false;
  }
  for (final key in ['minItems', 'maxItems']) {
    if (raw.containsKey(key) && (raw[key] is! int || raw[key] < 0))
      return false;
  }
  if (raw.containsKey('enum') &&
      (raw['enum'] is! List ||
          (raw['enum'] as List).any(
            (value) => value is Map || value is List,
          ))) {
    return false;
  }
  final props = raw['properties'];
  if (raw.containsKey('properties') &&
      (props is! Json ||
          !props.values.every((v) => _schema(v, depth: depth + 1)))) {
    return false;
  }
  final required = raw['required'];
  if (raw.containsKey('required') &&
      (required is! List || !required.every((key) => key is String)))
    return false;
  final additional = raw['additionalProperties'];
  return (!raw.containsKey('items') ||
          _schema(raw['items'], depth: depth + 1)) &&
      (!raw.containsKey('additionalProperties') ||
          additional is bool ||
          _schema(additional, depth: depth + 1));
}

/// Validate the wire shape before admitting text and discarding other media.
List<String> mcpTextResult(Json result) {
  final content = result['content'];
  if (content is! List ||
      (result.containsKey('isError') && result['isError'] is! bool)) {
    throw ToolFailure('mcpInvalidResponse');
  }
  final text = <String>[];
  for (final item in content) {
    if (item is! Json) throw ToolFailure('mcpInvalidResponse');
    final type = item['type'];
    final valid = switch (type) {
      'text' => item['text'] is String,
      'image' ||
      'audio' => item['data'] is String && item['mimeType'] is String,
      'resource_link' => item['uri'] is String && item['name'] is String,
      'resource' =>
        item['resource'] is Json &&
            item['resource']['uri'] is String &&
            (item['resource']['text'] is String ||
                item['resource']['blob'] is String),
      _ => false,
    };
    if (!valid) throw ToolFailure('mcpInvalidResponse');
    if (type == 'text') text.add(item['text']);
  }
  return text;
}
