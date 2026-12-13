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
  ModelProfile(this.settings, {this.instructions});
  final Json settings;
  final String? instructions;

  static Future<ModelProfile> load(
    ConfigurationSource source, {
    TextSource? instructions,
    TextSource? projectMemory,
  }) async {
    final profile = await source();
    final text =
        await instructions?.call() ?? profile['instructions'] as String?;
    final memory = await projectMemory?.call();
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
      transport ?? ioTransport(settings['baseUrl']),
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
  return [
    if (instructions != null) instructions,
    'Project memory from MEMORY.md:\n\n$memory',
  ].join('\n\n');
}
