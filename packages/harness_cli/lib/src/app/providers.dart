import 'dart:io';
import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/configuration.dart';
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
Json defaults(String provider) {
  final entry =
      providers[provider] ??
      (throw FormatException('Unknown provider $provider'));
  return {
    'provider': provider,
    'model': entry.$3,
    'baseUrl': entry.$2,
    'stream': provider != 'openai',
    'permissionMode': 'default',
  };
}

Json describeProvider(String name) {
  final d = defaults(name);
  return {
    'name': name,
    'provider': name,
    'adapter': name == 'openai' ? 'openai-chat' : name,
    'model': d['model'],
    'endpointOrigin': Uri.parse(d['baseUrl']).origin,
    'endpointKind': 'native',
    'streamingDefault': d['stream'],
  };
}

class ClientFactory {
  const ClientFactory();
  ModelClient build(
    Json profile,
    Map<String, String> env, {
    required String apiKey,
  }) {
    if (profile['provider'] == 'scripted')
      return profile['model'] == 'test'
          ? ScriptedClient()
          : DemoClient(profile['uiLanguage'] == 'zh');
    final entry =
        providers[profile['provider']] ??
        (throw FormatException('Unknown protocol ${profile['provider']}.'));
    final client = ModelProfile(
      profile,
      instructions: profile['instructionsFile'] == null
          ? profile['instructions'] as String?
          : File(profile['instructionsFile']).readAsStringSync(),
    ).build(entry.$4, apiKey: apiKey);
    if (profile['thinkingLevel'] case final ThinkingLevel level) {
      client.thinkingLevel = level;
      client.thinkingBudget = null;
    } else if (profile['provider'] == 'anthropic') {
      client.thinkingBudget = int.tryParse(
        env['ANTHROPIC_THINKING_BUDGET'] ?? '',
      );
    }
    return client;
  }
}
