import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'http_io.dart';
import 'http_transport.dart';
import 'runtime.dart';

/// Operator-owned settings. Return a fresh consistent snapshot per call.
typedef ConfigurationSource = FutureOr<Json> Function();
typedef TextSource = FutureOr<String?> Function();

class JsonFileSource {
  const JsonFileSource(this.file);
  final File file;
  Json read({void Function(String)? onRead}) {
    final text = file.readAsStringSync();
    onRead?.call(text);
    final decoded = jsonDecode(text);
    if (decoded is! Json) throw const FormatException('Invalid config schema.');
    return decoded;
  }
}

typedef WireAdapter =
    WireClient Function(String, String, Transport, bool, int?);

/// Hosts select the provider registry and supply credentials separately.
class ModelProfile {
  /// A model name is required. Streaming defaults to false. A base URL is
  /// required only if the host does not inject its own transport.
  ModelProfile(Json settings, {this.instructions})
    : settings = Map.unmodifiable({'stream': false, ...settings}) {
    final model = settings['model'], limit = settings['maxOutputTokens'];
    if (model is! String ||
        model.trim().isEmpty ||
        this.settings['stream'] is! bool ||
        limit != null && (limit is! int || limit <= 0) ||
        settings['instructions'] != null && settings['instructions'] is! String)
      throw const FormatException('Invalid model profile');
    final base = settings['baseUrl'];
    if (base != null) {
      if (base is! String) throw const FormatException('Invalid base URL');
      ioTransport(base);
    }
  }
  final Json settings;
  final String? instructions;

  static Future<ModelProfile> load(
    ConfigurationSource source, {
    TextSource? instructions,
    TextSource? projectMemory,
  }) async {
    final profile = await readHostSource('model', source);
    final configured = profile['instructions'];
    if (configured != null && configured is! String)
      throw const FormatException('Invalid model instructions');
    final text = instructions == null
        ? configured
        : await readHostSource('instructions', instructions) ?? configured;
    final memory = projectMemory == null
        ? null
        : await readHostSource('project memory', projectMemory);
    return ModelProfile(profile, instructions: withProjectMemory(text, memory));
  }

  WireClient build(
    WireAdapter adapter, {
    required String apiKey,
    Transport? transport,
  }) {
    final client = adapter(
      settings['model'],
      apiKey,
      transport ??
          ioTransport(
            settings['baseUrl'] ??
                (throw const FormatException('Missing base URL')),
          ),
      settings['stream'],
      settings['maxOutputTokens'],
    );
    client.instructions = instructions;
    return client;
  }
}

String? withProjectMemory(String? instructions, String? memory) {
  if (memory == null || memory.isEmpty) return instructions;
  if (utf8.encode(memory).length > 64 * 1024)
    throw const FormatException('Project memory exceeds 64 KiB.');
  return appendProjectMemory(instructions, memory);
}

/// Compose already size-checked text. Redaction can expand the original bytes.
String? appendProjectMemory(String? instructions, String? memory) {
  if (memory == null || memory.isEmpty) return instructions;
  return [
    if (instructions != null) instructions,
    'Project memory from MEMORY.md:\n\n$memory',
  ].join('\n\n');
}

Future<T> readHostSource<T>(String source, FutureOr<T> Function() read) async {
  try {
    return await read();
  } on ToolFailure {
    rethrow;
  } on HostFailure {
    rethrow;
  } catch (e) {
    throw HostFailure(source, e);
  }
}
