import 'dart:convert';

import '../runtime.dart';
import '../model.dart';
import '../http_transport.dart';

class OpenAiChatClient extends WireClient with StructuredWireOutput {
  @override
  Map<String, String> get errorKinds => const {
    'insufficient_quota': 'quotaExhausted',
    'context_length_exceeded': 'contextOverflow',
    'server_error': 'transient',
    'rate_limit_exceeded': 'rateLimited',
    'invalid_request_error': 'invalidRequest',
    'unknown_parameter': 'invalidRequest',
    'unsupported_parameter': 'invalidRequest',
  };
  OpenAiChatClient(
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
    this.includeStreamUsage = true,
    this.disableThinking = false,
  });
  final bool includeStreamUsage, disableThinking;

  @override
  String get adapter => 'openai-chat';
  @override
  String get path => 'chat/completions';
  @override
  Map<String, String> get headers => {
    if (key.isNotEmpty) 'Authorization': 'Bearer $key',
  };

  @override
  Json request(List<Json> messages, Map<String, Json> tools) {
    final lastUser = messages.lastIndexWhere((m) => m['role'] == 'user');
    return {
      'model': model,
      'messages': [
        if (instructions != null) {'role': 'system', 'content': instructions},
        for (final (index, m) in messages.indexed)
          if (m['role'] == 'tool')
            {
              'role': 'tool',
              'tool_call_id': requiredCallId(m),
              'content': jsonEncode(m['result']),
            }
          else if (calls(m).isNotEmpty)
            {
              'role': 'assistant',
              'content': m['preamble'],
              if (lastUser >= 0 && index > lastUser && m['role'] == 'assistant')
                if (m['continuation'] case {
                  'adapter': final String source,
                  'data': final String reasoning,
                } when source == adapter && reasoning.isNotEmpty)
                  'reasoning_content': reasoning,
              'tool_calls': [
                for (final c in calls(m))
                  {
                    'id': requiredCallId(c),
                    'type': 'function',
                    'function': {'name': c['name'], 'arguments': arguments(c)},
                  },
              ],
            }
          else
            {
              'role': m['role'],
              'content': imageBlocks(m).isEmpty
                  ? m['text']
                  : [
                      if (m['text'] != null && m['text'] != '')
                        {'type': 'text', 'text': m['text']},
                      for (final image in imageBlocks(m))
                        {
                          'type': 'image_url',
                          'image_url': {'url': imageDataUrl(image)},
                        },
                    ],
            },
      ],
      if (tools.isNotEmpty) 'parallel_tool_calls': false,
      if (tools.isNotEmpty)
        'tools': [
          for (final t in tools.entries)
            {
              'type': 'function',
              'function': {
                'name': t.key,
                if (t.value['description'] != null)
                  'description': t.value['description'],
                'parameters': t.value,
                'strict': false,
              },
            },
        ],
      if (streaming) 'stream': true,
      if (streaming && includeStreamUsage)
        'stream_options': {'include_usage': true},
      if (disableThinking) 'thinking': {'type': 'disabled'},
      if (!disableThinking && thinkingEffort != null)
        'reasoning_effort': thinkingEffort,
      if (maxOutputTokens != null) 'max_tokens': maxOutputTokens,
    };
  }

  @override
  Json structuredRequest(
    List<Json> messages,
    Map<String, Json> tools,
    Json outputSchema,
  ) => {
    ...request(messages, tools),
    'response_format': {
      'type': 'json_schema',
      'json_schema': {
        'name': 'structured_output',
        'strict': true,
        'schema': outputSchema,
      },
    },
  };

  @override
  Stream<ModelDelta> decode(Stream<Json> frames) async* {
    final offered = <String>{
      if (frames is WireFrames)
        for (final tool in frames.body['tools'] as List? ?? const [])
          if (tool['function']?['name'] case final String name) name,
    };
    // Some compatible servers stream prefixes or successive name fragments.
    // Only assemble these against offered names, never join conflicting calls.
    final pending = <int, ({String name, String? id, StringBuffer args})>{};
    String? reason;
    var refusal = false;
    final reasoning = StringBuffer();
    final started = <int, (String?, String?)>{};
    final receivedArguments = <int>{};
    final pendingEmptyObjects = <int>{};
    await for (final frame in frames) {
      if (frame['model'] case final String model) {
        yield ResponseModelReported(model);
      }
      final usage = frame['usage'];
      if (usage != null)
        yield UsageReported({
          'inputTokens': usage['prompt_tokens'],
          'outputTokens': usage['completion_tokens'],
          if (usage['prompt_tokens_details']?['cached_tokens'] != null)
            'cachedInputTokens':
                usage['prompt_tokens_details']['cached_tokens'],
          if (usage['prompt_tokens_details']?['cache_write_tokens'] != null)
            'cacheWriteTokens':
                usage['prompt_tokens_details']['cache_write_tokens'],
          if (usage['completion_tokens_details']?['reasoning_tokens'] != null)
            'reasoningTokens':
                usage['completion_tokens_details']['reasoning_tokens'],
        });
      if (frame['error'] != null) throw mappedError(frame['error']);
      for (final c
          in (frame['choices'] as List)
              .where((c) => (c['index'] ?? 0) == 0)
              .take(1)) {
        if (reason != null) throw const ModelError('protocol');
        final m = c['delta'] ?? c['message'];
        if (m['refusal'] is String) {
          refusal = true;
          yield TextDelta(m['refusal']);
        }
        if (m['reasoning_content'] case final String text
            when text.isNotEmpty) {
          reasoning.write(text);
          yield ThinkingDelta(text);
        } else if (m['reasoning'] case final String text when text.isNotEmpty) {
          yield ThinkingDelta(text);
        }
        if (m['content'] is String) yield TextDelta(m['content']);
        for (final citation
            in (m['annotations'] as List? ?? []).whereType<Json>()) {
          yield CitationReported('openai-chat', citation);
        }
        var index = 0;
        for (final call in m['tool_calls'] ?? []) {
          final f = call['function'];
          final position = call['index'] as int? ?? index;
          index++;
          var name = f['name'] as String?, id = call['id'] as String?;
          var arg = f['arguments'] as String? ?? '';
          if (streaming && arg.isNotEmpty) {
            // Some proxies send an empty object before the real arguments.
            if (receivedArguments.add(position) && arg.trim() == '{}') {
              pendingEmptyObjects.add(position);
              arg = '';
            } else if (pendingEmptyObjects.remove(position) &&
                !arg.trimLeft().startsWith('{')) {
              arg = '{}$arg';
            }
          }
          if (streaming && name == '') name = null;
          if (streaming && !started.containsKey(position)) {
            final prefix = pending[position];
            if (prefix != null) {
              if (id != null && prefix.id != null && id != prefix.id)
                throw const ModelError('protocol');
              id ??= prefix.id;
              name = name == null || name.startsWith(prefix.name)
                  ? name ?? prefix.name
                  : prefix.name + name;
            }
            final candidate = name ?? '';
            final partial = offered.any(
              (tool) =>
                  tool.length > candidate.length && tool.startsWith(candidate),
            );
            if (prefix != null && !partial && !offered.contains(candidate)) {
              throw const ModelError('protocol');
            }
            if (partial) {
              final args = prefix?.args ?? StringBuffer();
              args.write(arg);
              pending[position] = (name: candidate, id: id, args: args);
              continue;
            }
            if (prefix != null) {
              pending.remove(position);
              arg = prefix.args.toString() + arg;
            }
          }
          final previous = started[position];
          if (previous == null) {
            started[position] = (name, id);
          } else if (!streaming ||
              (name != null && name != previous.$1) ||
              (id != null && id != previous.$2)) {
            throw const ModelError('protocol');
          }
          if (previous != null &&
              arg.isEmpty &&
              pendingEmptyObjects.contains(position)) {
            continue;
          }
          yield CallFragment(
            position,
            arg,
            name: previous == null ? name : null,
            id: previous == null ? id : null,
          );
        }
        reason = c['finish_reason'] ?? reason;
      }
    }
    // An exact name can also be a prefix. Commit the shorter match only
    // after all fragments for its slot have arrived.
    for (final entry in pending.entries) {
      final call = entry.value;
      if (!offered.contains(call.name)) throw const ModelError('protocol');
      started[entry.key] = (call.name, call.id);
      yield CallFragment(
        entry.key,
        call.args.toString(),
        name: call.name,
        id: call.id,
      );
    }
    for (final position in pendingEmptyObjects) {
      yield CallFragment(position, '{}');
    }
    if (reason == null) return;
    final stop = refusal
        ? 'refusal'
        : switch (reason) {
            'stop' => 'endTurn',
            'tool_calls' || 'function_call' => 'toolUse',
            'length' => 'maxOutputTokens',
            'content_filter' => 'contentFilter',
            _ => 'other',
          };
    yield AttemptCompleted(
      stop,
      reason,
      continuation:
          (stop == 'toolUse' || stop == 'endTurn') &&
              started.isNotEmpty &&
              reasoning.isNotEmpty
          ? reasoning.toString()
          : null,
    );
  }
}
