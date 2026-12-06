import 'dart:io';
import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/http_io.dart';
import 'scripted_client.dart';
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
Json defaults(String provider, Map<String, String> env) {
  final entry =
      providers[provider] ??
      (throw FormatException('Unknown provider $provider'));
  return {
    'provider': provider,
    'model': env['${entry.$1}_MODEL'] ?? entry.$3,
    'baseUrl': env['${entry.$1}_BASE_URL'] ?? entry.$2,
    'apiKeyEnv': '${entry.$1}_API_KEY',
    'stream': provider != 'openai',
    'tier': 'safe',
  };
}

Json describeProvider(String name, Map<String, String> env) {
  final d = defaults(name, env), origin = Uri.parse(d['baseUrl']).origin;
  return {
    'name': name,
    'provider': name,
    'adapter': name == 'openai' ? 'openai-chat' : name,
    'apiKeyVariable': d['apiKeyEnv'],
    'configured': (env[d['apiKeyEnv']] ?? '').isNotEmpty,
    'model': d['model'],
    'endpointOrigin': origin,
    'endpointKind': origin == Uri.parse(providers[name]!.$2).origin
        ? 'native'
        : 'gateway',
    'streamingDefault': d['stream'],
  };
}

class ClientFactory {
  const ClientFactory();
  ModelClient build(Json profile, Map<String, String> env) {
    if (profile['provider'] == 'scripted')
      return profile['model'] == 'test'
          ? ScriptedClient()
          : DemoClient(profile['uiLanguage'] == 'zh');
    final entry =
        providers[profile['provider']] ??
        (throw FormatException('Unknown protocol ${profile['provider']}.'));
    // A local endpoint may take no key at all.
    final key = profile['apiKeyEnv'] == null ? '' : env[profile['apiKeyEnv']];
    if (key == null || key.isEmpty && profile['apiKeyEnv'] != null)
      throw FormatException(
        'Set ${profile['apiKeyEnv']} before sending a message.',
      );
    final client = entry.$4(
      profile['model'],
      key,
      ioTransport(profile['baseUrl']),
      profile['stream'],
      profile['maxOutputTokens'],
    );
    if (profile['instructionsFile'] != null)
      client.instructions = File(
        profile['instructionsFile'],
      ).readAsStringSync();
    if (profile['provider'] == 'anthropic')
      client.thinkingBudget = int.tryParse(
        env['ANTHROPIC_THINKING_BUDGET'] ?? '',
      );
    return client;
  }
}
