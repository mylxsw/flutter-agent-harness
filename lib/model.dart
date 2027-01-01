import 'dart:convert';
import 'src/image_file_stub.dart' if (dart.library.io) 'src/image_file_io.dart';
import 'runtime.dart';

typedef Emit = void Function(String type, Json data);

/// A provider-neutral image attached to a user message.
final class ImageContent {
  static const maxBytes = 5 * 1024 * 1024;
  static const _mimeTypes = {
    'image/png',
    'image/jpeg',
    'image/gif',
    'image/webp',
  };
  final String mimeType, data;

  ImageContent._(this.mimeType, this.data);

  factory ImageContent(String mimeType, List<int> bytes) {
    if (!_mimeTypes.contains(mimeType) ||
        bytes.isEmpty ||
        bytes.length > maxBytes) {
      throw const FormatException('Invalid image attachment');
    }
    return ImageContent._(mimeType, base64Encode(bytes));
  }

  static Future<ImageContent> fromFile(HostImageFile file) async {
    final bytes = await readImageFile(file, maxBytes + 1);
    bool starts(List<int> signature, [int offset = 0]) =>
        bytes.length >= offset + signature.length &&
        signature.indexed.every((part) => bytes[offset + part.$1] == part.$2);
    final mimeType = switch (bytes) {
      _ when starts([137, 80, 78, 71, 13, 10, 26, 10]) => 'image/png',
      _ when starts([255, 216, 255]) => 'image/jpeg',
      _ when starts(ascii.encode('GIF87a')) || starts(ascii.encode('GIF89a')) =>
        'image/gif',
      _ when starts(ascii.encode('RIFF')) && starts(ascii.encode('WEBP'), 8) =>
        'image/webp',
      _ => throw const FormatException('Unsupported image format'),
    };
    return ImageContent(mimeType, bytes);
  }

  Json toJson() => {'type': 'image', 'mimeType': mimeType, 'data': data};
}

Iterable<Json> imageBlocks(Json message) sync* {
  if (message['role'] != 'user' || message['images'] is! List) return;
  for (final block in message['images']) {
    if (block is Json && block['type'] == 'image') yield block;
  }
}

String imageDataUrl(Json block) =>
    'data:${block['mimeType']};base64,${block['data']}';

class ModelError implements Exception {
  final String kind;
  final Duration? retryAfter;
  final int? httpStatus;
  const ModelError(this.kind, {this.retryAfter, this.httpStatus});
  bool get retryable => [
    'rateLimited',
    'transient',
    'overloaded',
    'truncatedStream',
    'timeout',
    'stalled',
  ].contains(kind);
  Json toJson() => {
    'kind': kind,
    if (httpStatus != null) 'httpStatus': httpStatus,
    if (retryAfter != null) 'retryAfterMs': retryAfter!.inMilliseconds,
  };
  @override
  String toString() => kind;
}

/// An adapter can rebuild a rejected request from neutral, durable history.
class ContinuationRecovery extends ModelError {
  final List<Json> Function(List<Json>) rebuild;
  ContinuationRecovery(this.rebuild) : super('invalidRequest');
}

abstract interface class ModelInstructions {
  String? get instructions;
}

abstract interface class TokenCounter {
  Future<int?> countInput(
    List<Json> messages,
    Map<String, Json> schemas,
    Cancellation cancel,
  );
}

abstract interface class StreamingMode {
  bool get streaming;
}

abstract interface class ModelClient {
  String get adapter;
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  );
}

/// Optional capability for model clients that accept a response JSON Schema.
abstract interface class StructuredModelClient implements ModelClient {
  Stream<ModelDelta> streamStructured(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel, {
    required Json outputSchema,
  });
}

sealed class ModelDelta {
  const ModelDelta();
}

/// Provider-emitted display text for reasoning, separate from the answer.
class ThinkingDelta extends ModelDelta {
  final String text;
  ThinkingDelta(this.text);
}

enum ThinkingLevel { off, low, medium, high }

/// Credentials a model adapter needs the host to protect in evidence.
abstract interface class ModelCredentialSource {
  Iterable<String> get credentialValues;
}

class TextDelta extends ModelDelta {
  final String text;
  TextDelta(this.text);
}

class CallFragment extends ModelDelta {
  final int index;
  final String? name, id;
  final String arguments;
  CallFragment(this.index, this.arguments, {this.name, this.id});
}

/// Provider search citation or grounding metadata, in its native format.
class CitationReported extends ModelDelta {
  final String provider;
  final Json data;
  CitationReported(this.provider, this.data);
}

class UsageReported extends ModelDelta {
  final Json usage;
  UsageReported(this.usage);
}

class ResponseModelReported extends ModelDelta {
  final String model;
  ResponseModelReported(this.model);
}

class AttemptCompleted extends ModelDelta {
  final String reason, raw;
  final Object? continuation;
  AttemptCompleted(this.reason, this.raw, {this.continuation});
}

class _Call {
  final String name;
  final String? id;
  final arguments = StringBuffer();
  _Call(this.name, this.id);
}

class ResponseAssembler {
  final void Function(Json)? onAccounting;

  /// Redacts malformed arguments before truncation. Null omits the snippet.
  final String? Function(String toolName, String raw)? redactArgumentError;
  final void Function(String)? onThinking;
  ResponseAssembler({
    this.onAccounting,
    this.redactArgumentError,
    this.onThinking,
  });

  final text = StringBuffer();
  final _calls = <int, _Call>{};

  // Count bytes before validation, including rejected fragments, without
  // retaining a second copy of provider output.
  int _outputBytes = 0;
  int get estimatedOutputTokens => (_outputBytes + 2) ~/ 3;

  final citations = <Json>[];
  final usage = <String, dynamic>{};
  String? responseModel;
  AttemptCompleted? terminal;
  Json accounting({bool partial = false}) => {
    if (responseModel != null) 'responseModel': responseModel,
    if (usage.isNotEmpty)
      'usage': {...usage, 'source': 'provider', if (partial) 'partial': true},
  };
  void add(ModelDelta event) {
    if (event is TextDelta) {
      _outputBytes += utf8.encode(event.text).length;
    } else if (event is ThinkingDelta) {
      _outputBytes += utf8.encode(event.text).length;
    } else if (event is CallFragment) {
      _outputBytes +=
          utf8.encode(event.name ?? '').length +
          utf8.encode(event.arguments).length;
    }
    if (terminal != null)
      throw FormatException('Unexpected data after terminal event');
    switch (event) {
      case TextDelta():
        text.write(event.text);
      case ThinkingDelta():
        onThinking?.call(event.text);
      case CallFragment():
        if (event.name != null && _calls.containsKey(event.index))
          throw FormatException('Duplicate tool call');
        final call = _calls[event.index] ??= _Call(
          event.name ?? (throw FormatException('Missing tool name')),
          event.id,
        );
        call.arguments.write(event.arguments);
      case CitationReported():
        citations.add({'provider': event.provider, 'data': event.data});
      case UsageReported():
        // Streaming usage frames carry cumulative values. An omitted field
        // cannot erase a value reported earlier by the same attempt.
        var changed = false;
        for (final entry in event.usage.entries) {
          if (entry.value case final int count when count >= 0) {
            changed |= usage[entry.key] != count;
            usage[entry.key] = count;
          }
        }
        if (changed) onAccounting?.call(accounting());
      case ResponseModelReported():
        if (event.model.trim().isNotEmpty && event.model != responseModel) {
          responseModel = event.model;
          onAccounting?.call(accounting());
        }
      case AttemptCompleted():
        terminal = event;
    }
  }

  Reply finish() {
    final end = terminal ?? (throw const ModelError('truncatedStream'));
    if (end.reason == 'contextWindowExceeded')
      throw const ModelError('contextOverflow');
    if (!['endTurn', 'toolUse'].contains(end.reason))
      return Reply.incomplete(end.reason);
    if (_calls.isEmpty) {
      if (end.reason == 'toolUse' || text.isEmpty)
        throw const ModelError('emptyResponse');
      return Reply.answer(text.toString());
    }
    final indices = _calls.keys.toList()..sort();
    final requests = <RequestedTool>[];
    for (final index in indices) {
      final call = _calls[index]!;
      final raw = call.arguments.toString();
      Object? decoded;
      String? error;
      try {
        decoded = raw.isEmpty ? <String, dynamic>{} : jsonDecode(raw);
        if (decoded is! Json) error = 'notAnObject';
      } on FormatException {
        error = 'invalidJson';
      }
      final safeRaw = error == null || redactArgumentError == null
          ? raw
          : redactArgumentError!(call.name, raw);
      requests.add(
        RequestedTool(
          call.name,
          decoded is Json ? decoded : {},
          providerId: call.id,
          argumentsError: error == null
              ? null
              : {
                  'code': error,
                  if (safeRaw != null && safeRaw.isNotEmpty)
                    'raw': _argumentSnippet(safeRaw),
                },
        ),
      );
    }
    return Reply.calls(requests);
  }

  static String _argumentSnippet(String raw) {
    const limit = 200;
    if (raw.length <= limit) return raw;
    var end = limit - 1;
    final last = raw.codeUnitAt(end - 1);
    if (last >= 0xd800 && last <= 0xdbff) end--;
    return '${raw.substring(0, end)}…';
  }
}

List<Json> schemaErrors(Json schema, Object? value, [String path = r'$']) {
  final errors = <Json>[];
  void issue(String message) => errors.add({'path': path, 'message': message});
  for (final key in ['anyOf', 'oneOf']) {
    if (schema[key] case final List branches) {
      final matches = branches
          .whereType<Json>()
          .where((branch) => schemaErrors(branch, value, path).isEmpty)
          .length;
      if (matches == 0 || key == 'oneOf' && matches != 1)
        issue('Value does not match $key');
    }
  }
  final valid = switch (schema['type']) {
    'object' => value is Json,
    'array' => value is List,
    'string' => value is String,
    'integer' => value is int,
    'number' => value is num,
    'boolean' => value is bool,
    'null' => value == null,
    _ => true,
  };
  if (!valid) {
    issue('Expected ${schema['type']}');
    return errors;
  }
  if (schema['enum'] is List && !(schema['enum'] as List).contains(value))
    issue('Value is outside the allowed choices');
  if (value is num) {
    if (schema['minimum'] != null && value < schema['minimum'])
      issue('Below minimum');
    if (schema['maximum'] != null && value > schema['maximum'])
      issue('Above maximum');
  }
  if (value is List) {
    if (schema['minItems'] != null && value.length < schema['minItems'])
      issue('Too few items');
    if (schema['maxItems'] != null && value.length > schema['maxItems'])
      issue('Too many items');
    if (schema['items'] is Json) {
      for (final (i, item) in value.indexed) {
        errors.addAll(schemaErrors(schema['items'], item, '$path[$i]'));
      }
    }
  }
  if (value is Json) {
    for (final key in schema['required'] ?? []) {
      if (!value.containsKey(key)) issue('Missing required property $key');
    }
    for (final e in value.entries) {
      final spec =
          schema['properties']?[e.key] ?? schema['additionalProperties'];
      if (spec is Json)
        errors.addAll(schemaErrors(spec, e.value, '$path.${e.key}'));
      if (spec == false) issue('Unknown property ${e.key}');
    }
  }
  return errors;
}
