import 'dart:convert';

import '../runtime.dart';
import '../src/digest.dart' show digest;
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
    final reasoning = <int, Json>{};
    final calls = <int, _ResponseCall>{};
    var refusal = false, terminal = false;
    final items = _ResponseItems();
    final text = _ResponseText();
    final summaries = <(int, int), StringBuffer>{};
    final streamedAnnotations = <(int, int, String)>{};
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
      if (streaming &&
          frame['type'] == 'response.output_text.annotation.added') {
        if (frame['annotation'] case final Json citation) {
          streamedAnnotations.add((
            frame['output_index'] as int? ?? 0,
            frame['content_index'] as int? ?? 0,
            digest(citation),
          ));
          yield CitationReported(adapter, citation);
        }
      } else if ((!streaming || frame['type'] == 'response.completed') &&
          response?['status'] != 'failed' &&
          response?['output'] is List) {
        // Some gateways expose annotations only in the final snapshot.
        for (final (i, item) in (response['output'] as List).indexed) {
          if (item['type'] != 'message') continue;
          for (final (j, part)
              in (item['content'] as List? ?? const []).indexed) {
            if (part['type'] != 'output_text') continue;
            for (final citation
                in (part['annotations'] as List? ?? []).whereType<Json>()) {
              if (!streaming ||
                  !streamedAnnotations.contains((i, j, digest(citation)))) {
                yield CitationReported(adapter, citation);
              }
            }
          }
        }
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
      if (event == 'response.output_item.added' ||
          event == 'response.output_item.done') {
        items.observe(
          index,
          item as Json,
          finalItem: event == 'response.output_item.done',
        );
      } else if (streaming &&
          event != 'response.completed' &&
          event != 'response.incomplete' &&
          event != 'response.failed' &&
          event != 'error') {
        items.observePart(index, event, frame);
      }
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
          call.add(arguments);
          yield CallFragment(index, arguments, name: call.name, id: call.id);
        case 'response.function_call_arguments.delta':
          final call = calls[index] ?? (throw const ModelError('protocol'));
          final delta = frame['delta'] as String;
          call.add(delta);
          yield CallFragment(index, delta);
        case 'response.function_call_arguments.done':
          final call = calls[index] ?? (throw const ModelError('protocol'));
          call.complete(frame);
        case 'response.output_item.done' when item['type'] == 'function_call':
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
            items.requireSnapshotCoverage(output.length);
            for (final (i, rawItem) in output.indexed) {
              final entry = rawItem as Json;
              items.observe(i, entry, finalItem: true);
              switch (entry['type']) {
                case 'message':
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
              !items.incomplete;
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

/// Reconciles all addressed events with the items in the final response.
final class _ResponseItems {
  final _byIndex = <int, ({String? type, String? id})>{};
  final _indicesById = <String, int>{};
  final _completed = <int>{};
  var incomplete = false;

  void observe(int index, Json item, {required bool finalItem}) {
    _bind(index, item['type'] as String, _optionalId(item, 'id'));
    final status = item['status'];
    if (item.containsKey('status')) {
      final progressing =
          status == 'in_progress' && !finalItem && !_completed.contains(index);
      incomplete |= status != 'completed' && !progressing;
    }
    if (finalItem || status == 'completed') _completed.add(index);
  }

  void observePart(int index, Object? event, Json frame) {
    final id = _optionalId(frame, 'item_id');
    // Some compatible endpoints omit addressing on text-only frames.
    if (id == null && !frame.containsKey('output_index')) return;
    final type = switch (event) {
      final String name
          when name.startsWith('response.output_text.') ||
              name.startsWith('response.refusal.') ||
              name.startsWith('response.content_part.') =>
        'message',
      final String name
          when name.startsWith('response.function_call_arguments.') =>
        'function_call',
      final String name
          when name.startsWith('response.reasoning_summary_') ||
              name.startsWith('response.reasoning_text.') =>
        'reasoning',
      _ => null,
    };
    _bind(index, type, id);
  }

  void requireSnapshotCoverage(int length) {
    if (_byIndex.keys.any((index) => index >= length)) {
      throw const ModelError('protocol');
    }
  }

  static String? _optionalId(Json source, String key) {
    if (!source.containsKey(key)) return null;
    if (source[key] case final String id when id.trim().isNotEmpty) return id;
    throw const ModelError('protocol');
  }

  void _bind(int index, String? type, String? id) {
    final prior = _byIndex[index];
    if (index < 0 ||
        prior != null &&
            (prior.type != null && type != null && prior.type != type ||
                prior.id != null && id != null && prior.id != id)) {
      throw const ModelError('protocol');
    }
    if (id != null && _indicesById.putIfAbsent(id, () => index) != index) {
      throw const ModelError('protocol');
    }
    _byIndex[index] = (type: prior?.type ?? type, id: prior?.id ?? id);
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
      name = item['name'] as String {
    if (id.isEmpty || name.isEmpty) throw const ModelError('protocol');
  }

  final String id, name;
  final _arguments = StringBuffer();
  bool finished = false;

  void add(String delta) {
    if (finished) throw const ModelError('protocol');
    _arguments.write(delta);
  }

  void complete(Json frame, {bool finalItem = false}) {
    if ((finalItem || frame.containsKey('name')) && frame['name'] != name ||
        (finalItem || frame.containsKey('call_id')) && frame['call_id'] != id ||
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
