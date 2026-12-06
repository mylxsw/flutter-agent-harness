import 'dart:convert';
import '../runtime.dart';
import '../model.dart';
import '../http_transport.dart';

class OpenAiResponsesClient extends WireClient {
  @override
  Map<String, String> get errorKinds => const {
    'insufficient_quota': 'quotaExhausted',
    'context_length_exceeded': 'contextOverflow',
    'server_error': 'transient',
    'rate_limit_exceeded': 'rateLimited',
  };
  OpenAiResponsesClient(
    super.model,
    super.key,
    super.transport,
    super.streaming,
    super.maxOutputTokens,
  );
  @override
  String get adapter => 'openai-responses';
  @override
  String get path => 'responses';
  @override
  Map<String, String> get headers => {
    if (key.isNotEmpty) 'Authorization': 'Bearer $key',
  };
  @override
  Json request(List<Json> messages, Map<String, Json> tools) => {
    'model': model,
    'store': false,
    if (instructions != null) 'instructions': instructions,
    'parallel_tool_calls': false,
    'stream': streaming,
    'include': ['reasoning.encrypted_content'],
    'max_output_tokens': maxOutputTokens ?? 8192,
    'input': [
      for (final m in messages) ...[
        if (m['continuation']?['adapter'] == adapter)
          ...m['continuation']['data'],
        if (m['role'] == 'tool')
          {
            'type': 'function_call_output',
            'call_id': m['providerId'],
            'output': jsonEncode(m['result']),
          }
        else if ((m['preamble'] ?? m['text']) != null)
          {
            'role': m['role'],
            'content': [
              {
                'type': m['role'] == 'assistant' ? 'output_text' : 'input_text',
                'text': m['preamble'] ?? m['text'],
              },
            ],
          },
        for (final c in calls(m))
          {
            'type': 'function_call',
            'name': c['name'],
            'call_id': c['providerId'],
            'arguments': arguments(c),
          },
      ],
    ],
    'tools': [
      for (final t in tools.entries)
        {
          'type': 'function',
          'name': t.key,
          'description': t.value['description'] ?? '',
          'parameters': t.value,
          'strict': false,
        },
    ],
  };
  @override
  Stream<ModelDelta> decode(Stream<Json> frames) async* {
    final reasoning = <Json>[], fragments = <int, StringBuffer>{};
    bool refusal = false;
    final finished = <int>{};
    await for (final frame in frames) {
      if (!streaming && frame['output'] is List) {
        for (final (i, item) in (frame['output'] as List).indexed) {
          switch (item['type']) {
            case 'function_call':
              fragments[i] = StringBuffer(item['arguments']);
              yield CallFragment(
                i,
                item['arguments'],
                name: item['name'],
                id: item['call_id'],
              );
            case 'reasoning':
              reasoning.add(item);
            case 'message':
              for (final part in item['content']) {
                if (part['type'] == 'refusal') {
                  refusal = true;
                  yield TextDelta(part['refusal']);
                }
                if (part['type'] == 'output_text')
                  yield TextDelta(part['text']);
              }
          }
        }
        final usage = frame['usage'];
        if (usage != null)
          yield UsageReported({
            'inputTokens': usage['input_tokens'],
            'outputTokens': usage['output_tokens'],
            if (usage['input_tokens_details']?['cached_tokens'] != null)
              'cachedInputTokens':
                  usage['input_tokens_details']['cached_tokens'],
            if (usage['output_tokens_details']?['reasoning_tokens'] != null)
              'reasoningTokens':
                  usage['output_tokens_details']['reasoning_tokens'],
          });
        final raw = frame['incomplete_details']?['reason'] ?? frame['status'];
        yield AttemptCompleted(
          refusal
              ? 'refusal'
              : switch (raw) {
                  'completed' => fragments.isEmpty ? 'endTurn' : 'toolUse',
                  'max_output_tokens' => 'maxOutputTokens',
                  'content_filter' => 'contentFilter',
                  _ => 'other',
                },
          raw,
          continuation: reasoning.isEmpty ? null : reasoning,
        );
        continue;
      }
      final item = frame['item'], index = frame['output_index'] as int? ?? 0;
      switch (frame['type']) {
        case 'response.output_text.delta':
          yield TextDelta(frame['delta']);
        case 'response.refusal.delta':
          refusal = true;
          yield TextDelta(frame['delta']);
        case 'response.output_item.added' when item['type'] == 'function_call':
          fragments[index] = StringBuffer();
          yield CallFragment(
            index,
            '',
            name: item['name'],
            id: item['call_id'],
          );
        case 'response.function_call_arguments.delta':
          if (finished.contains(index)) throw const ModelError('protocol');
          fragments[index]!.write(frame['delta']);
          yield CallFragment(index, frame['delta']);
        case 'response.function_call_arguments.done':
          finished.add(index);
          if (frame['arguments'] != fragments[index].toString())
            throw FormatException('Inconsistent tool arguments');
        case 'response.output_item.done' when item['type'] == 'function_call':
          if (item['arguments'] != fragments[index]?.toString())
            throw const ModelError('protocol');
          finished.add(index);
        case 'response.output_item.done' when item['type'] == 'reasoning':
          reasoning.add(item);
        case 'response.completed' || 'response.incomplete':
          if (frame['type'] == 'response.completed' &&
              fragments.keys.any((i) => !finished.contains(i)))
            throw const ModelError('protocol');
          final res = frame['response'], usage = res['usage'];
          if (usage != null)
            yield UsageReported({
              'inputTokens': usage['input_tokens'],
              'outputTokens': usage['output_tokens'],
              if (usage['input_tokens_details']?['cached_tokens'] != null)
                'cachedInputTokens':
                    usage['input_tokens_details']['cached_tokens'],
              if (usage['output_tokens_details']?['reasoning_tokens'] != null)
                'reasoningTokens':
                    usage['output_tokens_details']['reasoning_tokens'],
            });
          final raw = res['incomplete_details']?['reason'] ?? 'completed';
          yield AttemptCompleted(
            refusal
                ? 'refusal'
                : switch (raw) {
                    'max_output_tokens' => 'maxOutputTokens',
                    'content_filter' => 'contentFilter',
                    'completed' => fragments.isEmpty ? 'endTurn' : 'toolUse',
                    _ => 'other',
                  },
            raw,
            continuation: reasoning.isEmpty ? null : reasoning,
          );
        case 'error' || 'response.failed':
          throw mappedError(
            frame['response']?['error'] ?? frame['error'] ?? frame,
          );
      }
    }
  }
}
