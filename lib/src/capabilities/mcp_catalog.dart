import '../../policy_host.dart' show digest;
import '../../runtime.dart';
import 'stdio_mcp.dart';

final _toolName = RegExp(r'^[A-Za-z0-9_.-]{1,96}$');

Future<Map<String, Json>> mcpCatalog(
  StdioMcp client,
  String source,
  String launchRevision,
  Set<String> reserved,
) async {
  final catalog = <String, Json>{};
  final cursors = <String>{};
  String? cursor;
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
          !_schema(tool['inputSchema'], root: true) ||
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
      final meta = {
        'name': name,
        'description': description,
        'inputSchema': tool['inputSchema'],
      };
      catalog[id] = {
        ...meta,
        'id': id,
        'effect': 'exec',
        'revision': '$launchRevision.${digest(meta)}',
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

// The runtime validates this JSON Schema subset. Reject other assertions
// rather than advertising constraints the host cannot enforce.
bool _schema(Object? raw, {int depth = 0, bool root = false}) {
  if (raw is! Json ||
      depth > 12 ||
      raw.keys.any(
        (key) => !{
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
