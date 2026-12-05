import 'dart:io';
import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/http_io.dart';
import 'package:flutter_agent_harness/providers/openai_chat.dart';
import 'package:flutter_agent_harness/providers/openai_responses.dart';
import 'package:flutter_agent_harness/providers/anthropic.dart';
import 'package:flutter_agent_harness/providers/gemini.dart';

final providers = {
  'openai': (
    'OPENAI',
    'https://api.openai.com/v1',
    'gpt-4.1-mini',
    OpenAiChatClient.new,
  ),
  'openai-responses': (
    'OPENAI',
    'https://api.openai.com/v1',
    'gpt-4.1-mini',
    OpenAiResponsesClient.new,
  ),
  'anthropic': (
    'ANTHROPIC',
    'https://api.anthropic.com',
    'claude-sonnet-5-5',
    AnthropicClient.new,
  ),
  'gemini': (
    'GEMINI',
    'https://generativelanguage.googleapis.com/v1beta',
    'gemini-2.5-flash',
    GeminiClient.new,
  ),
};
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
  return entry.$4(
    env['${prefix}_MODEL'] ?? entry.$3,
    key,
    ioTransport(env['${prefix}_BASE_URL'] ?? entry.$2),
    stream,
    int.tryParse(options['--max-output-tokens'] ?? ''),
  );
}
