import 'dart:convert';

import 'package:json_schema/json_schema.dart';

/// A compiled JSON Schema for validating final output. References are resolved
/// locally, without network requests. The default dialect is Draft 7.
final class OutputSchema {
  factory OutputSchema(Object? schema) {
    try {
      final encoded = jsonEncode(schema);
      final document = _freeze(jsonDecode(encoded));
      if (document is! Map<String, dynamic> && document is! bool) {
        throw const FormatException();
      }
      if (document is Map && document.containsKey(r'$schema')) {
        final dialect = document[r'$schema'];
        if (dialect is! String || SchemaVersion.fromString(dialect) == null) {
          throw const FormatException();
        }
      }
      return OutputSchema._(document!, encoded, JsonSchema.create(document));
    } catch (_) {
      throw const FormatException('Could not load a valid JSON Schema.');
    }
  }

  OutputSchema._(this.document, this.json, this._validator);

  /// An immutable snapshot of the original schema, including all constraints.
  final Object document;
  final String json;
  final JsonSchema _validator;

  static Object? _freeze(Object? value) => switch (value) {
    final Map<String, dynamic> map => Map<String, dynamic>.unmodifiable(
      map.map((key, child) => MapEntry(key, _freeze(child))),
    ),
    final List<dynamic> list => List<dynamic>.unmodifiable(list.map(_freeze)),
    _ => value,
  };

  /// Parses a single JSON value and rejects values outside Dart's finite
  /// numeric range.
  static Object? parse(String answer) {
    final Object? value;
    try {
      value = jsonDecode(answer);
    } on FormatException {
      throw const FormatException('Schema validation requires a JSON answer.');
    }
    _checkFinite(value);
    return value;
  }

  static void _checkFinite(Object? value) {
    switch (value) {
      case final num number when !number.isFinite:
        throw const FormatException(
          'Schema validation requires finite JSON numbers.',
        );
      case final List<dynamic> items:
        items.forEach(_checkFinite);
      case final Map<String, dynamic> fields:
        fields.values.forEach(_checkFinite);
    }
  }

  /// Throws [FormatException] when a decoded JSON value violates the schema.
  void validate(Object? value) {
    _checkFinite(value);
    final ValidationResults result;
    try {
      result = _validator.validate(value, validateFormats: true);
    } catch (_) {
      throw const FormatException(
        'Could not validate the answer against the JSON Schema.',
      );
    }
    if (result.isValid) return;
    // Schema paths give repair prompts actionable constraints without echoing
    // arbitrary content from the rejected model output.
    final paths = result.errors
        .map((error) => error.schemaPath)
        .where((path) => path.isNotEmpty && path.length <= 160)
        .toSet()
        .take(4)
        .join(', ');
    throw FormatException(
      'Answer does not match the JSON Schema.'
      '${paths.isEmpty ? '' : ' Check schema paths: $paths.'}',
    );
  }

  /// Parses and validates a single complete JSON value.
  Object? decode(String answer) {
    final value = parse(answer);
    validate(value);
    return value;
  }
}
