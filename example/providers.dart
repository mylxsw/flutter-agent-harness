import 'dart:io';
import 'constraints.dart' show parseDuration;
import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/http_io.dart';
import 'package:flutter_agent_harness/providers/openai_chat.dart'; // adapter:openai
import 'package:flutter_agent_harness/providers/openai_responses.dart'; // adapter:openai
import 'package:flutter_agent_harness/providers/anthropic.dart'; // adapter:anthropic
import 'package:flutter_agent_harness/providers/gemini.dart'; // adapter:gemini

// dart format off
final providers = {
  'openai': ( // adapter:openai
    'OPENAI', // adapter:openai
    'https://api.openai.com/v1', // adapter:openai
    'gpt-4.1-mini', // adapter:openai
    OpenAiChatClient.new, // adapter:openai
  ), // adapter:openai
  'openai-responses': ( // adapter:openai
    'OPENAI', // adapter:openai
    'https://api.openai.com/v1', // adapter:openai
    'gpt-4.1-mini', // adapter:openai
    OpenAiResponsesClient.new, // adapter:openai
  ), // adapter:openai
  'anthropic': ( // adapter:anthropic
    'ANTHROPIC', // adapter:anthropic
    'https://api.anthropic.com', // adapter:anthropic
    'claude-sonnet-5-5', // adapter:anthropic
    AnthropicClient.new, // adapter:anthropic
  ), // adapter:anthropic
  'gemini': ( // adapter:gemini
    'GEMINI', // adapter:gemini
    'https://generativelanguage.googleapis.com/v1beta', // adapter:gemini
    'gemini-2.5-flash', // adapter:gemini
    GeminiClient.new, // adapter:gemini
  ), // adapter:gemini
};
// dart format on
Json describeProvider(String provider) {
  final entry =
          providers[provider] ??
          (throw FormatException('Unknown provider $provider')),
      env = Platform.environment;
  final origin = Uri.parse(env['${entry.$1}_BASE_URL'] ?? entry.$2).origin;
  return {
    'name': provider,
    'provider': provider,
    'adapter': provider == 'openai' ? 'openai-chat' : provider,
    'apiKeyVariable': '${entry.$1}_API_KEY',
    'configured': (env['${entry.$1}_API_KEY'] ?? '').isNotEmpty,
    'model': env['${entry.$1}_MODEL'] ?? entry.$3,
    'endpointOrigin': origin,
    'endpointKind': origin == Uri.parse(entry.$2).origin ? 'native' : 'gateway',
    'streamingDefault': provider != 'openai',
  };
}

ModelClient nativeClient(String? provider, Map<String, String> options) {
  final entry =
      providers[provider] ??
      (throw FormatException('Unknown provider $provider'));
  final env = Platform.environment,
      prefix = entry.$1,
      key = env['${prefix}_API_KEY'];
  if (key == null || key.isEmpty)
    throw StateError('Set ${prefix}_API_KEY for live mode');
  final stream = switch (options['--stream']) {
    'on' => true,
    'off' => false,
    null => provider != 'openai',
    _ => throw FormatException('Expected --stream on or off'),
  };
  final client = entry.$4(
    env['${prefix}_MODEL'] ?? entry.$3,
    key,
    ioTransport(
      env['${prefix}_BASE_URL'] ?? entry.$2,
      idle: parseDuration(options['--stream-idle-timeout'] ?? '120s'),
    ),
    stream,
    int.tryParse(options['--max-output-tokens'] ?? ''),
  );
  final file = options['--instructions-file'];
  if (file != null) client.instructions = File(file).readAsStringSync();
  client.providerCounting = options['--token-count'] == 'provider';
  if (provider == 'anthropic' && env['ANTHROPIC_THINKING_BUDGET'] != null)
    client.thinkingBudget = int.parse(env['ANTHROPIC_THINKING_BUDGET']!);
  return client;
}
