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
  });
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
    'max_output_tokens': maxOutputTokens ?? 8192,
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
    if (tools.isNotEmpty)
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
    final reasoning = <int, Json>{};
    final calls = <int, _ResponseCall>{};
    var refusal = false, incompleteItem = false, terminal = false;
    final text = _ResponseText();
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
      if (terminal) throw const ModelError('protocol');
      final response = streaming ? frame['response'] : frame;
      final event = streaming
          ? frame['type']
          : switch (frame['status']) {
              'completed' => 'response.completed',
              'failed' => 'response.failed',
              _ => 'response.incomplete',
            };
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
      final item = frame['item'], index = frame['output_index'] as int? ?? 0;
      switch (event) {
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
        case 'response.content_part.added' || 'response.content_part.done':
          final part = frame['part'] as Json;
          refusal |= part['type'] == 'refusal';
          if (event == 'response.content_part.done' &&
              part['type'] == 'output_text') {
            final partIndex = frame['content_index'] as int? ?? 0;
            for (final delta in text.complete((
              index,
              partIndex,
            ), part['text'])) {
              yield delta;
            }
          }
        case 'response.output_item.added' when item['type'] == 'message':
          refusal |= _messageParts(
            item,
          ).any((part) => part['type'] == 'refusal');
        case 'response.output_item.done' when item['type'] == 'message':
          incompleteItem |= _incompleteItem(item);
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
          if (calls.containsKey(index)) throw const ModelError('protocol');
          final call = calls[index] = _ResponseCall(item);
          final arguments = item['arguments'] as String? ?? '';
          call.add(frame, arguments);
          yield CallFragment(index, arguments, name: call.name, id: call.id);
        case 'response.function_call_arguments.delta':
          final call = calls[index] ?? (throw const ModelError('protocol'));
          final delta = frame['delta'] as String;
          call.add(frame, delta);
          yield CallFragment(index, delta);
        case 'response.function_call_arguments.done':
          final call = calls[index] ?? (throw const ModelError('protocol'));
          call.complete(frame);
        case 'response.output_item.done' when item['type'] == 'function_call':
          incompleteItem |= _incompleteItem(item);
          final call = calls[index] ?? (throw const ModelError('protocol'));
          if (!_incompleteItem(item)) call.complete(item, finalItem: true);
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
          terminal = true;
          final details = response['incomplete_details'];
          final output = response.containsKey('output')
              ? response['output'] as List
              : null;
          final snapshot = <(int, int), String>{};
          final finalCalls = <int, Json>{};
          if (output != null) {
            for (final (i, rawItem) in output.indexed) {
              final entry = rawItem as Json;
              switch (entry['type']) {
                case 'message':
                  incompleteItem |= _incompleteItem(entry);
                  for (final (position, part) in _messageParts(entry).indexed) {
                    if (part['type'] == 'refusal') {
                      refusal = true;
                      if (part['refusal'] case final String message
                          when !streaming) {
                        yield TextDelta(message);
                      }
                    } else if (part['type'] == 'output_text') {
                      final value = part['text'] as String;
                      if (streaming) {
                        snapshot[(i, position)] = value;
                      } else {
                        yield TextDelta(value);
                      }
                    }
                  }
                case 'function_call':
                  incompleteItem |= _incompleteItem(entry);
                  finalCalls[i] = entry;
                case 'reasoning':
                  reasoning.putIfAbsent(i, () => entry);
                  for (final delta in readSummary(i, entry)) {
                    yield delta;
                  }
              }
            }
          }
          final completed =
              event == 'response.completed' &&
              (!response.containsKey('status') ||
                  response['status'] == 'completed') &&
              details == null &&
              !incompleteItem;
          if (completed && !refusal) {
            if (streaming && output != null) {
              for (final delta in text.verify(snapshot)) {
                yield delta;
              }
            }
            if (streaming) {
              if (output != null) {
                if (calls.length != finalCalls.length) {
                  throw const ModelError('protocol');
                }
                for (final entry in finalCalls.entries) {
                  final call =
                      calls[entry.key] ?? (throw const ModelError('protocol'));
                  call.complete(entry.value, finalItem: true);
                }
              }
              if (calls.values.any((call) => !call.finished)) {
                throw const ModelError('protocol');
              }
            } else {
              for (final entry in finalCalls.entries) {
                final call = calls[entry.key] = _ResponseCall(entry.value);
                final arguments = _finalArguments(entry.value);
                yield CallFragment(
                  entry.key,
                  arguments,
                  name: call.name,
                  id: call.id,
                );
              }
            }
            if (calls.values.map((call) => call.id).toSet().length !=
                calls.length) {
              throw const ModelError('protocol');
            }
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
                      calls.isEmpty ? 'endTurn' : 'toolUse',
                    _ => 'other',
                  },
            raw,
            continuation: reasoning.isEmpty ? null : reasoning.values.toList(),
          );
        case 'error' || 'response.failed':
          throw mappedError(response?['error'] ?? frame['error'] ?? frame);
      }
    }
  }
}

bool _incompleteItem(Json item) =>
    item.containsKey('status') && item['status'] != 'completed';

List<Json> _messageParts(Json item) =>
    (item['content'] as List? ?? const []).cast<Json>();

String _finalArguments(Json item) {
  if (item['arguments'] case final String arguments when arguments.isNotEmpty) {
    return arguments;
  }
  throw const ModelError('protocol');
}

/// A call may be dispatched only after its final evidence confirms the stream.
final class _ResponseCall {
  _ResponseCall(Json item)
    : id = item['call_id'] as String,
      name = item['name'] as String,
      itemId = item['id'] as String? {
    if (id.isEmpty || name.isEmpty) throw const ModelError('protocol');
  }

  final String id, name;
  final String? itemId;
  final _arguments = StringBuffer();
  bool finished = false;

  void add(Json frame, String delta) {
    if (finished ||
        (itemId != null &&
            frame.containsKey('item_id') &&
            frame['item_id'] != itemId)) {
      throw const ModelError('protocol');
    }
    _arguments.write(delta);
  }

  void complete(Json frame, {bool finalItem = false}) {
    final itemKey = finalItem ? 'id' : 'item_id';
    if ((finalItem || frame.containsKey('name')) && frame['name'] != name ||
        (finalItem || frame.containsKey('call_id')) && frame['call_id'] != id ||
        itemId != null &&
            frame.containsKey(itemKey) &&
            frame[itemKey] != itemId ||
        _finalArguments(frame) != _arguments.toString()) {
      throw const ModelError('protocol');
    }
    finished = true;
  }
}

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
