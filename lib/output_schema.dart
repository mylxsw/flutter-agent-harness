import 'dart:convert';

import 'package:json_schema/json_schema.dart';

import 'src/strict_schema_validator.dart';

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
      return OutputSchema._(document!, encoded, compileOutputSchema(document));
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

  /// Parses a single JSON value with finite numbers that retain their
  /// decimal value when represented as Dart numbers.
  static Object? parse(String answer) {
    final Object? value;
    try {
      value = jsonDecode(answer);
    } on FormatException {
      throw const FormatException('Schema validation requires a JSON answer.');
    }
    _checkFinite(value);
    _checkNumberPrecision(answer);
    return value;
  }

  static final _number = RegExp(
    r'-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?',
  );

  static void _checkNumberPrecision(String source) {
    // JSON syntax has already been checked. Scan the original tokens so bits
    // lost to rounding or underflow cannot satisfy an exact constraint.
    var inString = false;
    for (var offset = 0; offset < source.length; offset++) {
      final code = source.codeUnitAt(offset);
      if (code == 0x22) {
        inString = !inString;
      } else if (inString) {
        if (code == 0x5c) offset++;
      } else if (code == 0x2d || code >= 0x30 && code <= 0x39) {
        final match = _number.matchAsPrefix(source, offset)!;
        final token = match.group(0)!;
        final parsed = jsonDecode(token) as num;
        if (!_retainsDecimalValue(token, parsed)) {
          throw const FormatException(
            'Schema validation requires JSON numbers without precision loss.',
          );
        }
        offset = match.end - 1;
      }
    }
  }

  static bool _retainsDecimalValue(String token, num parsed) {
    final decimal = _decimalValue(token);
    if (decimal.$2 < BigInt.zero) {
      return decimal == _decimalValue(parsed.toString());
    }
    // Shortest double formatting can print the same decimal token even
    // when the underlying whole number is different.
    if (!parsed.isFinite || parsed.remainder(1) != 0) return false;
    return decimal == _decimalValue(BigInt.from(parsed).toString());
  }

  static final _exponentMarker = RegExp('[eE]');
  static final _leadingZeros = RegExp(r'^0+');
  static final _trailingZeros = RegExp(r'0+$');

  static (String, BigInt) _decimalValue(String token) {
    final parts = token.split(_exponentMarker);
    final negative = parts.first.startsWith('-');
    final significand = negative ? parts.first.substring(1) : parts.first;
    final point = significand.indexOf('.');
    final places = point < 0 ? 0 : significand.length - point - 1;
    final digits = significand
        .replaceAll('.', '')
        .replaceFirst(_leadingZeros, '');
    if (digits.isEmpty) return ('0', BigInt.zero);
    final normalized = digits.replaceFirst(_trailingZeros, '');
    final exponent = parts.length == 1 ? BigInt.zero : BigInt.parse(parts.last);
    final scale =
        exponent + BigInt.from(digits.length - normalized.length - places);
    return (negative ? '-$normalized' : normalized, scale);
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
    final List<String> errors;
    try {
      errors = strictSchemaErrors(_validator, value);
    } catch (_) {
      throw const FormatException(
        'Could not validate the answer against the JSON Schema.',
      );
    }
    if (errors.isEmpty) return;
    // Schema paths give repair prompts actionable constraints without echoing
    // arbitrary content from the rejected model output.
    final paths = errors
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
