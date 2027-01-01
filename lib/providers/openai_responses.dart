import 'dart:convert';

import '../runtime.dart';
import '../model.dart';
import '../http_transport.dart';

class OpenAiResponsesClient extends WireClient with StructuredWireOutput {
  @override
  Map<String, String> get errorKinds => const {
    'insufficient_quota': 'quotaExhausted',
    'context_length_exceeded': 'contextOverflow',
    'server_error': 'transient',
    'rate_limit_exceeded': 'rateLimited',
  };
  @override
  ModelError mappedError(
    Object? payload, [
    ModelError fallback = const ModelError('protocol'),
  ]) {
    final parameter = payload is Map ? payload['param'] : null;
    if (parameter is String &&
        const {
          'unsupported_parameter',
          'unknown_parameter',
          'invalid_parameter',
          'invalid_json_schema',
          'unsupported_value',
          'invalid_request_error',
        }.contains(errorCode(payload)) &&
        (parameter == 'text' ||
            parameter == 'text.format' ||
            parameter.startsWith('text.format.') ||
            parameter.startsWith('text.format['))) {
      return ModelError(
        'unsupportedStructuredOutput',
        httpStatus: fallback.httpStatus,
      );
    }
    return super.mappedError(payload, fallback);
  }

  OpenAiResponsesClient(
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
    this.webSearch = false,
  });
  final bool webSearch;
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
    if (tools.isNotEmpty) 'parallel_tool_calls': false,
    'stream': streaming,
    if (thinkingEffort case final String effort)
      'reasoning': {'effort': effort, 'summary': 'auto'},
    'include': ['reasoning.encrypted_content'],
    if (maxOutputTokens != null) 'max_output_tokens': maxOutputTokens,
    'input': [
      for (final m in messages) ...[
        if (m['continuation']?['adapter'] == adapter)
          ...m['continuation']['data'],
        if (m['role'] == 'tool')
          {
            'type': 'function_call_output',
            'call_id': requiredCallId(m),
            'output': jsonEncode(m['result']),
          }
        else if ((m['preamble'] ?? m['text']) != null ||
            imageBlocks(m).isNotEmpty)
          {
            'role': m['role'],
            'content': [
              if ((m['preamble'] ?? m['text']) != null &&
                  (m['text'] != '' || imageBlocks(m).isEmpty))
                {
                  'type': m['role'] == 'assistant'
                      ? 'output_text'
                      : 'input_text',
                  'text': m['preamble'] ?? m['text'],
                },
              for (final image in imageBlocks(m))
                {'type': 'input_image', 'image_url': imageDataUrl(image)},
            ],
          },
        for (final c in calls(m))
          {
            'type': 'function_call',
            'name': c['name'],
            'call_id': requiredCallId(c),
            'arguments': arguments(c),
          },
      ],
    ],
    if (tools.isNotEmpty || webSearch)
      'tools': [
        if (webSearch) {'type': 'web_search_preview'},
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
  Json structuredRequest(
    List<Json> messages,
    Map<String, Json> tools,
    Json outputSchema,
  ) => {
    ...request(messages, tools),
    'text': {
      'format': {
        'type': 'json_schema',
        'name': 'structured_output',
        'strict': true,
        'schema': outputSchema,
      },
    },
  };

  @override
  Stream<ModelDelta> decode(Stream<Json> frames) async* {
    final reasoning = <int, Json>{}, fragments = <int, StringBuffer>{};
    var refusal = false, incompleteMessage = false;
    final text = _ResponseText();
    final finished = <int>{};
    final summaries = <(int, int), StringBuffer>{};
    String summarySuffix(int index, int part, String text) {
      final shown = summaries.putIfAbsent((index, part), StringBuffer.new);
      if (!text.startsWith(shown.toString())) return '';
      final suffix = text.substring(shown.length);
      shown.write(suffix);
      return suffix;
    }

    Iterable<ThinkingDelta> readSummary(int index, Json item) sync* {
      if (item['summary'] is! List) return;
      for (final (part, entry) in (item['summary'] as List).indexed) {
        if (entry is Json &&
            entry['type'] == 'summary_text' &&
            entry['text'] is String) {
          final suffix = summarySuffix(index, part, entry['text']);
          if (suffix.isNotEmpty) yield ThinkingDelta(suffix);
        }
      }
    }

    await for (final frame in frames) {
      final response = streaming ? frame['response'] : frame;
      if (response?['model'] case final String model) {
        yield ResponseModelReported(model);
      }
      if (response?['usage'] case final Json usage) {
        yield UsageReported({
          'inputTokens': usage['input_tokens'],
          'outputTokens': usage['output_tokens'],
          if (usage['input_tokens_details']?['cached_tokens'] != null)
            'cachedInputTokens': usage['input_tokens_details']['cached_tokens'],
          if (usage['output_tokens_details']?['reasoning_tokens'] != null)
            'reasoningTokens':
                usage['output_tokens_details']['reasoning_tokens'],
        });
      }
      if (!streaming && frame['status'] == 'failed') {
        throw mappedError(frame['error']);
      }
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
              reasoning[i] = item;
              for (final delta in readSummary(i, item)) {
                yield delta;
              }
            case 'message':
              for (final part in item['content']) {
                if (part['type'] == 'refusal') {
                  refusal = true;
                  yield TextDelta(part['refusal']);
                }
                if (part['type'] == 'output_text') {
                  yield TextDelta(part['text']);
                  for (final citation
                      in (part['annotations'] as List? ?? [])
                          .whereType<Json>()) {
                    yield CitationReported('openai-responses', citation);
                  }
                }
              }
          }
        }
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
          continuation: reasoning.isEmpty ? null : reasoning.values.toList(),
        );
        continue;
      }
      final item = frame['item'], index = frame['output_index'] as int? ?? 0;
      switch (frame['type']) {
        case 'response.output_text.annotation.added':
          if (frame['annotation'] case final Json citation) {
            yield CitationReported('openai-responses', citation);
          }
        case 'response.output_text.delta':
          final part = frame['content_index'] as int? ?? 0;
          final delta = frame['delta'] as String;
          text.add((index, part), delta);
          yield TextDelta(delta);
        case 'response.output_text.done':
          final part = frame['content_index'] as int? ?? 0;
          for (final delta in text.complete((index, part), frame['text'])) {
            yield delta;
          }
        case 'response.refusal.delta':
          refusal = true;
          yield TextDelta(frame['delta']);
        case 'response.refusal.done':
          refusal = true;
        case 'response.content_part.done':
          final part = frame['part'] as Json;
          refusal |= part['type'] == 'refusal';
          if (part['type'] == 'output_text') {
            final partIndex = frame['content_index'] as int? ?? 0;
            for (final delta in text.complete((
              index,
              partIndex,
            ), part['text'])) {
              yield delta;
            }
          }
        case 'response.output_item.done' when item['type'] == 'message':
          incompleteMessage |= _incompleteMessage(item);
          final parts = _messageParts(item);
          refusal |= parts.any((part) => part['type'] == 'refusal');
          for (final (position, part) in parts.indexed) {
            if (part['type'] == 'output_text') {
              for (final delta in text.complete((
                index,
                position,
              ), part['text'])) {
                yield delta;
              }
            }
          }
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
        case 'response.reasoning_summary_text.delta':
          final part = frame['summary_index'] as int? ?? 0;
          if (frame['delta'] case final String text when text.isNotEmpty) {
            summaries.putIfAbsent((index, part), StringBuffer.new).write(text);
            yield ThinkingDelta(text);
          }
        case 'response.reasoning_summary_text.done':
          if (frame['text'] case final String text) {
            final suffix = summarySuffix(
              index,
              frame['summary_index'] as int? ?? 0,
              text,
            );
            if (suffix.isNotEmpty) yield ThinkingDelta(suffix);
          }
        case 'response.output_item.done' when item['type'] == 'reasoning':
          reasoning[index] = item;
          for (final delta in readSummary(index, item)) {
            yield delta;
          }
        case 'response.completed' || 'response.incomplete':
          final details = response['incomplete_details'];
          final output = response.containsKey('output')
              ? response['output'] as List
              : null;
          final snapshot = <(int, int), String>{};
          if (output != null) {
            for (final (i, entry) in output.indexed) {
              if (entry is Json && entry['type'] == 'message') {
                incompleteMessage |= _incompleteMessage(entry);
                for (final (position, part) in _messageParts(entry).indexed) {
                  refusal |= part['type'] == 'refusal';
                  if (part['type'] == 'output_text') {
                    snapshot[(i, position)] = part['text'] as String;
                  }
                }
              }
              if (entry is Json && entry['type'] == 'reasoning') {
                reasoning.putIfAbsent(i, () => entry);
                for (final delta in readSummary(i, entry)) {
                  yield delta;
                }
              }
            }
          }
          final completed =
              frame['type'] == 'response.completed' &&
              (!response.containsKey('status') ||
                  response['status'] == 'completed') &&
              details == null &&
              !incompleteMessage;
          if (completed && !refusal && output != null) {
            for (final delta in text.verify(snapshot)) {
              yield delta;
            }
          }
          if (completed &&
              !refusal &&
              fragments.keys.any((i) => !finished.contains(i))) {
            throw const ModelError('protocol');
          }
          final raw =
              details?['reason'] as String? ??
              (completed ? 'completed' : 'incomplete');
          yield AttemptCompleted(
            refusal
                ? 'refusal'
                : switch (raw) {
                    'max_output_tokens' => 'maxOutputTokens',
                    'content_filter' => 'contentFilter',
                    'completed' when completed =>
                      fragments.isEmpty ? 'endTurn' : 'toolUse',
                    _ => 'other',
                  },
            raw,
            continuation: reasoning.isEmpty ? null : reasoning.values.toList(),
          );
        case 'error' || 'response.failed':
          throw mappedError(
            frame['response']?['error'] ?? frame['error'] ?? frame,
          );
      }
    }
  }
}

bool _incompleteMessage(Json item) =>
    item.containsKey('status') && item['status'] != 'completed';

List<Json> _messageParts(Json item) =>
    (item['content'] as List? ?? const []).cast<Json>();

/// Reconciles the streamed text with the provider's finalized content.
final class _ResponseText {
  final _parts = <(int, int), StringBuffer>{};
  final _finalized = <(int, int)>{};
  final _emitted = StringBuffer();

  void add((int, int) key, String delta) {
    if (_finalized.contains(key)) throw const ModelError('protocol');
    _parts.putIfAbsent(key, StringBuffer.new).write(delta);
    _emitted.write(delta);
  }

  Iterable<TextDelta> complete((int, int) key, String finalText) sync* {
    final streamed = _parts[key];
    if (streamed == null) {
      add(key, finalText);
      if (finalText.isNotEmpty) yield TextDelta(finalText);
    } else if (streamed.toString() != finalText) {
      throw const ModelError('protocol');
    }
    _finalized.add(key);
  }

  Iterable<TextDelta> verify(Map<(int, int), String> snapshot) sync* {
    for (final part in snapshot.entries) {
      yield* complete(part.key, part.value);
    }
    if (_emitted.toString() != snapshot.values.join()) {
      throw const ModelError('protocol');
    }
  }
}
