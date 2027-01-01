import 'dart:convert';

import '../runtime.dart';
import '../model.dart';
import '../http_transport.dart';

class AnthropicClient extends WireClient with StructuredWireOutput {
  @override
  Map<String, String> get errorKinds => const {
    'rate_limit_error': 'rateLimited',
    'overloaded_error': 'overloaded',
    'api_error': 'transient',
    'authentication_error': 'authentication',
    'permission_error': 'permission',
    'invalid_request_error': 'invalidRequest',
  };
  @override
  ModelError mappedError(
    Object? payload, [
    ModelError fallback = const ModelError('protocol'),
  ]) {
    if (payload is Map &&
        errorCode(payload) == 'invalid_request_error' &&
        payload['message'].toString().toLowerCase().contains(
          'prompt is too long',
        )) {
      return ModelError('contextOverflow', httpStatus: fallback.httpStatus);
    }
    return super.mappedError(payload, fallback);
  }

  AnthropicClient(
    super.model,
    super.key,
    super.transport,
    super.streaming,
    super.maxOutputTokens, {
    super.thinkingLevel,
    super.thinkingBudget,
    super.extraHeaders,
    super.publicAttributionHeaders,
    super.endpointPath,
  });
  @override
  String get adapter => 'anthropic';
  @override
  String get path => 'v1/messages';
  @override
  String get countPath => 'v1/messages/count_tokens';
  @override
  Json countBody(Json body) => Map.of(body)
    ..remove('max_tokens')
    ..remove('stream');
  @override
  int? tokenCount(Json response) => response['input_tokens'];
  @override
  Map<String, String> get headers => {
    if (key.isNotEmpty) 'x-api-key': key,
    'anthropic-version': '2023-06-01',
  };
  @override
  Json request(List<Json> messages, Map<String, Json> tools) {
    final turns = <Json>[];
    for (final m in messages) {
      final role = m['role'] == 'assistant' ? 'assistant' : 'user';
      if (turns.isEmpty || turns.last['role'] != role)
        turns.add({'role': role, 'content': []});
      final blocks = turns.last['content'] as List;
      if (m['role'] == 'tool') {
        blocks.add({
          'type': 'tool_result',
          'tool_use_id': requiredCallId(m),
          'content': jsonEncode(m['result']),
          'is_error': [
            'failed',
            'rejected',
            'unavailable',
          ].contains(m['result']['status']),
        });
        continue;
      }
      if (m['continuation']?['adapter'] == adapter)
        blocks.addAll(m['continuation']['data']);
      final text = m['preamble'] ?? m['text'];
      if (text != null && (text != '' || imageBlocks(m).isEmpty))
        blocks.add({'type': 'text', 'text': text});
      for (final image in imageBlocks(m)) {
        blocks.add({
          'type': 'image',
          'source': {
            'type': 'base64',
            'media_type': image['mimeType'],
            'data': image['data'],
          },
        });
      }
      for (final c in calls(m)) {
        blocks.add({
          'type': 'tool_use',
          'id': requiredCallId(c),
          'name': c['name'],
          'input': c['arguments'],
        });
      }
    }
    final maxTokens = maxOutputTokens ?? 8192;
    final budget =
        thinkingBudget ??
        switch (thinkingLevel) {
          ThinkingLevel.off => null,
          ThinkingLevel.low => 1024,
          ThinkingLevel.medium => 4096,
          ThinkingLevel.high => 8192,
        };
    return {
      'model': model,
      'stream': streaming,
      'max_tokens': maxTokens,
      'messages': turns,
      if (instructions != null) 'system': instructions,
      if (budget != null &&
          budget > 0 &&
          maxTokens > 1024 &&
          !messages.any(
            (m) =>
                calls(m).isNotEmpty && m['continuation']?['adapter'] != adapter,
          ))
        'thinking': {
          'type': 'enabled',
          'budget_tokens': budget.clamp(1024, maxTokens - 1),
        },
      if (tools.isNotEmpty)
        'tools': [
          for (final t in tools.entries)
            {
              'name': t.key,
              'description': t.value['description'] ?? '',
              'input_schema': t.value,
            },
        ],
    };
  }

  @override
  Json structuredRequest(
    List<Json> messages,
    Map<String, Json> tools,
    Json outputSchema,
  ) => {
    ...request(messages, tools),
    'output_config': {
      'format': {'type': 'json_schema', 'schema': outputSchema},
    },
  };

  @override
  Stream<ModelDelta> decode(Stream<Json> frames) async* {
    String? reason;
    final cumulativeUsage = <String, dynamic>{};
    final thinking = <Json>[];
    final activeThinking = <int, Json>{};
    final openCalls = <int>{};
    await for (final frame in frames) {
      if (!streaming && frame['type'] == 'message') {
        if (frame['model'] case final String model) {
          yield ResponseModelReported(model);
        }
        if (frame['usage'] case final Json usage) {
          yield UsageReported(normalizeUsage(usage));
        }
        for (final (index, block) in (frame['content'] as List).indexed) {
          switch (block['type']) {
            case 'text':
              yield TextDelta(block['text']);
            case 'thinking':
              if (block['thinking'] case final String text
                  when text.isNotEmpty) {
                yield ThinkingDelta(text);
              }
              thinking.add(block);
            case 'redacted_thinking':
              thinking.add(block);
            case 'tool_use':
              yield CallFragment(
                index,
                jsonEncode(block['input']),
                name: block['name'],
                id: block['id'],
              );
          }
        }
        reason = frame['stop_reason'];
        yield terminal(reason, thinking);
        continue;
      }
      final delta = frame['delta'], block = frame['content_block'];
      switch (frame['type']) {
        case 'message_start':
          if (frame['message']['model'] case final String model) {
            yield ResponseModelReported(model);
          }
          if (frame['message']['usage'] case final Json usage) {
            cumulativeUsage.addAll(usage);
            yield UsageReported(normalizeUsage(cumulativeUsage));
          }
        case 'content_block_start':
          if (block['type'] == 'tool_use') {
            openCalls.add(frame['index']);
            yield CallFragment(
              frame['index'],
              '',
              name: block['name'],
              id: block['id'],
            );
          }
          if (block['type'] == 'thinking') {
            final current = {...(block as Json)};
            thinking.add(current);
            activeThinking[frame['index']] = current;
            if (current['thinking'] case final String text
                when text.isNotEmpty) {
              yield ThinkingDelta(text);
            }
          }
          if (block['type'] == 'redacted_thinking') thinking.add(block);
        case 'content_block_delta':
          switch (delta['type']) {
            case 'text_delta':
              yield TextDelta(delta['text']);
            case 'input_json_delta':
              yield CallFragment(frame['index'], delta['partial_json']);
            case 'thinking_delta':
              final current =
                  activeThinking[frame['index']] ??
                  (throw const ModelError('protocol'));
              final text = delta['thinking'] as String;
              current['thinking'] = (current['thinking'] ?? '') + text;
              if (text.isNotEmpty) yield ThinkingDelta(text);
            case 'signature_delta':
              final current =
                  activeThinking[frame['index']] ??
                  (throw const ModelError('protocol'));
              current['signature'] =
                  (current['signature'] ?? '') + delta['signature'];
          }
        case 'content_block_stop':
          openCalls.remove(frame['index']);
          activeThinking.remove(frame['index']);
        case 'message_delta':
          reason = delta['stop_reason'];
          if (frame['usage'] case final Json usage) {
            cumulativeUsage.addEntries(
              usage.entries.where((e) => e.value is int),
            );
            yield UsageReported(normalizeUsage(cumulativeUsage));
          }
        case 'message_stop':
          if (openCalls.isNotEmpty && reason == 'tool_use')
            throw const ModelError('protocol');
          if (reason == null) throw FormatException('Missing stop reason');
          yield terminal(reason, thinking);
        case 'error':
          throw mappedError(frame['error']);
      }
    }
  }

  Json normalizeUsage(Json usage) => {
    if (usage['input_tokens'] != null)
      'inputTokens':
          usage['input_tokens'] +
          (usage['cache_creation_input_tokens'] ?? 0) +
          (usage['cache_read_input_tokens'] ?? 0),
    if (usage['output_tokens'] != null) 'outputTokens': usage['output_tokens'],
    if (usage['cache_read_input_tokens'] != null)
      'cachedInputTokens': usage['cache_read_input_tokens'],
    if (usage['cache_creation_input_tokens'] != null)
      'cacheWriteTokens': usage['cache_creation_input_tokens'],
  };
  AttemptCompleted terminal(String? reason, List<Json> thinking) =>
      AttemptCompleted(
        switch (reason) {
          'end_turn' || 'stop_sequence' => 'endTurn',
          'tool_use' => 'toolUse',
          'max_tokens' => 'maxOutputTokens',
          'refusal' => 'refusal',
          'model_context_window_exceeded' => 'contextWindowExceeded',
          _ => 'other',
        },
        reason ?? 'unknown',
        continuation: thinking.isEmpty ? null : thinking,
      );
}
