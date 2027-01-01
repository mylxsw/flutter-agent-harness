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
    this.webSearch = false,
    this.omitMaxOutputTokens = false,
    this.disableThinking = false,
  });
  final bool webSearch, omitMaxOutputTokens, disableThinking;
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

  // A pause resumes the same server-side turn. Keep the extra requests local
  // to this subscription so callers see one terminal event and one usage total.
  static const _maxResumes = 3;

  Stream<ModelDelta> _search(WireFrames first) async* {
    var body = first.body;
    final cancel = first.cancel;
    final previous = <Json>[];
    final totals = <String, int>{};
    for (var resumes = 0; ; resumes++) {
      if (cancel.cancelled) throw const ModelError('cancelled');
      final page = resumes == 0
          ? first
          : frames(first.endpoint, body, streaming, cancel);
      final usage = <String, int>{};
      AttemptCompleted? end;
      var clientCall = false;
      String? container;
      await for (final event in _decodePage(
        page.map((frame) {
          final message = frame['message'] ?? frame['delta'] ?? frame;
          if (message case {'container': {'id': final String id}}) {
            container = id;
          }
          return frame;
        }),
      )) {
        if (end != null) throw const ModelError('protocol');
        if (event is AttemptCompleted) {
          end = event;
        } else if (event is UsageReported) {
          // Frames within one message are cumulative, separate messages add.
          for (final entry in event.usage.entries) {
            if (entry.value case final int count when count >= 0) {
              usage[entry.key] = (totals[entry.key] ?? 0) + count;
            }
          }
          yield UsageReported({...totals, ...usage});
        } else {
          if (event is CallFragment) clientCall = true;
          yield event;
        }
      }
      if (end == null) throw const ModelError('truncatedStream');
      if (end.raw != 'pause_turn') {
        if (previous.isNotEmpty && end.reason == 'toolUse') {
          yield AttemptCompleted(
            end.reason,
            end.raw,
            continuation: [...previous, ...?end.continuation as List<Json>?],
          );
        } else {
          yield end;
        }
        return;
      }
      final blocks = end.continuation as List<Json>?;
      if (clientCall || blocks == null || blocks.isEmpty) {
        throw const ModelError('protocol');
      }
      if (resumes == _maxResumes) {
        yield end;
        return;
      }
      totals.addAll(usage);
      previous.addAll(blocks);
      body = {
        ...body,
        if (container != null) 'container': container,
        'messages': [
          ...body['messages'] as List,
          {'role': 'assistant', 'content': blocks},
        ],
      };
    }
  }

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
      final replay = m['continuation']?['adapter'] == adapter
          ? m['continuation']['data'] as List
          : const [];
      blocks.addAll(replay);
      final text = m['preamble'] ?? m['text'];
      if (text != null &&
          (text != '' || imageBlocks(m).isEmpty) &&
          !replay.any((b) => b['type'] == 'text'))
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
      if (!omitMaxOutputTokens || maxOutputTokens != null)
        'max_tokens': maxTokens,
      if (disableThinking) 'thinking': {'type': 'disabled'},
      'messages': turns,
      if (instructions != null) 'system': instructions,
      if (!disableThinking &&
          budget != null &&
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
      if (tools.isNotEmpty || webSearch)
        'tools': [
          if (webSearch) {'type': 'web_search_20250305', 'name': 'web_search'},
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
    if (webSearch && frames is WireFrames) {
      yield* _search(frames);
    } else {
      yield* _decodePage(frames);
    }
  }

  Stream<ModelDelta> _decodePage(Stream<Json> frames) async* {
    String? reason;
    final cumulativeUsage = <String, dynamic>{};
    final replay = <Json>[];
    Iterable<ModelDelta> searchHits(Json block) sync* {
      if (!webSearch ||
          block['type'] != 'web_search_tool_result' ||
          block['content'] is! List)
        return;
      for (final hit in (block['content'] as List).whereType<Json>()) {
        if (hit['type'] == 'web_search_result' && hit['url'] is String) {
          yield CitationReported(adapter, {
            'url': hit['url'],
            if (hit['title'] is String) 'title': hit['title'],
          });
        }
      }
    }

    // Client calls are rebuilt from validated arguments in request(). All
    // other search blocks must be replayed in their original order.
    void retain(Json block) {
      final type = block['type'];
      if (webSearch
          ? type != 'tool_use'
          : const {
              'thinking',
              'redacted_thinking',
              'server_tool_use',
              'web_search_tool_result',
            }.contains(type))
        replay.add(block);
    }

    final activeText = <int, (Json, StringBuffer)>{};
    final activeThinking = <int, Json>{};
    final openCalls = <int>{};
    final serverInputs = <int, StringBuffer>{};
    final serverBlocks = <int, Json>{};
    await for (final frame in frames) {
      if (!streaming && frame['type'] == 'message') {
        if (frame['model'] case final String model) {
          yield ResponseModelReported(model);
        }
        if (frame['usage'] case final Json usage) {
          yield UsageReported(normalizeUsage(usage));
        }
        for (final (index, block) in (frame['content'] as List).indexed) {
          retain(block);
          for (final hit in searchHits(block)) {
            yield hit;
          }
          switch (block['type']) {
            case 'text':
              yield TextDelta(block['text']);
              for (final citation
                  in (block['citations'] as List? ?? []).whereType<Json>()) {
                yield CitationReported('anthropic', citation);
              }
            case 'thinking':
              if (block['thinking'] case final String text
                  when text.isNotEmpty) {
                yield ThinkingDelta(text);
              }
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
        yield terminal(reason, replay);
        continue;
      }
      final delta = frame['delta'];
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
          final block = {...frame['content_block'] as Json};
          retain(block);
          for (final hit in searchHits(block)) {
            yield hit;
          }
          if (webSearch && block['type'] == 'text') {
            activeText[frame['index']] = (
              block,
              StringBuffer(block['text'] ?? ''),
            );
            if (block['text'] case final String text when text.isNotEmpty) {
              yield TextDelta(text);
            }
            for (final citation
                in (block['citations'] as List? ?? []).whereType<Json>()) {
              yield CitationReported(adapter, citation);
            }
          }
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
            activeThinking[frame['index']] = block;
            if (block['thinking'] case final String text when text.isNotEmpty) {
              yield ThinkingDelta(text);
            }
          }
          if (block['type'] == 'server_tool_use') {
            serverBlocks[frame['index']] = block;
            serverInputs[frame['index']] = StringBuffer();
          }
        case 'content_block_delta':
          switch (delta['type']) {
            case 'text_delta':
              activeText[frame['index']]?.$2.write(delta['text']);
              yield TextDelta(delta['text']);
            case 'citations_delta':
              if (delta['citation'] case final Json citation) {
                final current = activeText[frame['index']]?.$1;
                if (current != null) {
                  current['citations'] = [
                    ...?current['citations'] as List?,
                    citation,
                  ];
                }
                yield CitationReported('anthropic', citation);
              }
            case 'input_json_delta':
              final serverInput = serverInputs[frame['index']];
              if (serverInput != null) {
                serverInput.write(delta['partial_json']);
              } else {
                yield CallFragment(frame['index'], delta['partial_json']);
              }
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
          final serverInput = serverInputs.remove(frame['index']);
          final serverBlock = serverBlocks.remove(frame['index']);
          if (serverInput != null && serverInput.isNotEmpty) {
            final input = jsonDecode(serverInput.toString());
            if (input is! Json) throw const ModelError('protocol');
            serverBlock!['input'] = input;
          }
          openCalls.remove(frame['index']);
          if (activeText.remove(frame['index']) case (
            final text,
            final buffer,
          )) {
            text['text'] = buffer.toString();
          }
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
          if (serverInputs.isNotEmpty) throw const ModelError('protocol');
          if (openCalls.isNotEmpty && reason == 'tool_use')
            throw const ModelError('protocol');
          if (reason == null) throw FormatException('Missing stop reason');
          if (reason == 'pause_turn' &&
              (activeText.isNotEmpty || activeThinking.isNotEmpty)) {
            throw const ModelError('protocol');
          }
          yield terminal(reason, replay);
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
  AttemptCompleted terminal(String? reason, List<Json> replay) {
    if (reason != 'pause_turn' && reason != 'tool_use') {
      replay = replay.where((b) => b['type'] != 'text').toList();
    }
    return AttemptCompleted(
      switch (reason) {
        'end_turn' || 'stop_sequence' => 'endTurn',
        'tool_use' => 'toolUse',
        'pause_turn' => 'pauseTurn',
        'max_tokens' => 'maxOutputTokens',
        'refusal' => 'refusal',
        'model_context_window_exceeded' => 'contextWindowExceeded',
        _ => 'other',
      },
      reason ?? 'unknown',
      continuation: replay.isEmpty ? null : replay,
    );
  }
}
