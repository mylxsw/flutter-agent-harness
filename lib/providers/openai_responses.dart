import 'dart:convert';
import '../runtime.dart';
import '../model.dart';
import '../http_transport.dart';

class OpenAiResponsesClient extends WireClient {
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
  Map<String, String> get headers => {'Authorization': 'Bearer $key'};
  @override
  Json request(List<Json> messages, Map<String, Json> tools) => {
    'model': model,
    'store': false,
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
    await for (final frame in frames) {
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
          fragments[index]!.write(frame['delta']);
          yield CallFragment(index, frame['delta']);
        case 'response.function_call_arguments.done':
          if (frame['arguments'] != fragments[index].toString())
            throw FormatException('Inconsistent tool arguments');
        case 'response.output_item.done' when item['type'] == 'reasoning':
          reasoning.add(item);
        case 'response.completed' || 'response.incomplete':
          final res = frame['response'], usage = res['usage'];
          if (usage != null)
            yield UsageReported({
              'inputTokens': usage['input_tokens'],
              'outputTokens': usage['output_tokens'],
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
          throw FormatException('Provider error');
      }
    }
  }
}
