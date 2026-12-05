import 'dart:convert';
import '../runtime.dart';
import '../model.dart';
import '../http_transport.dart';

class AnthropicClient extends WireClient {
  AnthropicClient(
    super.model,
    super.key,
    super.transport,
    super.streaming,
    super.maxOutputTokens,
  );
  @override
  String get adapter => 'anthropic';
  @override
  String get path => 'v1/messages';
  @override
  Map<String, String> get headers => {
    'x-api-key': key,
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
          'tool_use_id': m['providerId'],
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
      if (text != null) blocks.add({'type': 'text', 'text': text});
      for (final c in calls(m)) {
        blocks.add({
          'type': 'tool_use',
          'id': c['providerId'],
          'name': c['name'],
          'input': c['arguments'],
        });
      }
    }
    return {
      'model': model,
      'stream': streaming,
      'max_tokens': maxOutputTokens ?? 8192,
      'messages': turns,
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
  Stream<ModelDelta> decode(Stream<Json> frames) async* {
    String? reason;
    final thinking = <Json>[];
    await for (final frame in frames) {
      final delta = frame['delta'], block = frame['content_block'];
      switch (frame['type']) {
        case 'message_start':
          yield UsageReported({
            'inputTokens': frame['message']['usage']['input_tokens'],
          });
        case 'content_block_start':
          if (block['type'] == 'tool_use')
            yield CallFragment(
              frame['index'],
              '',
              name: block['name'],
              id: block['id'],
            );
          if (block['type'] == 'thinking') thinking.add({...block});
        case 'content_block_delta':
          switch (delta['type']) {
            case 'text_delta':
              yield TextDelta(delta['text']);
            case 'input_json_delta':
              yield CallFragment(frame['index'], delta['partial_json']);
            case 'thinking_delta':
              thinking.last['thinking'] =
                  (thinking.last['thinking'] ?? '') + delta['thinking'];
            case 'signature_delta':
              thinking.last['signature'] =
                  (thinking.last['signature'] ?? '') + delta['signature'];
          }
        case 'message_delta':
          reason = delta['stop_reason'];
          yield UsageReported({
            'outputTokens': frame['usage']['output_tokens'],
          });
        case 'message_stop':
          if (reason == null) throw FormatException('Missing stop reason');
          yield AttemptCompleted(
            switch (reason) {
              'end_turn' || 'stop_sequence' => 'endTurn',
              'tool_use' => 'toolUse',
              'max_tokens' => 'maxOutputTokens',
              'refusal' => 'refusal',
              _ => 'other',
            },
            reason,
            continuation: thinking.isEmpty ? null : thinking,
          );
        case 'error':
          throw FormatException('Provider error');
      }
    }
  }
}
