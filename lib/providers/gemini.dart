import 'dart:convert';

import '../runtime.dart';
import '../model.dart';
import '../http_transport.dart';

class GeminiClient extends WireClient with StructuredWireOutput {
  @override
  Map<String, String> get errorKinds => const {
    'RESOURCE_EXHAUSTED': 'rateLimited',
    'UNAVAILABLE': 'overloaded',
    'DEADLINE_EXCEEDED': 'timeout',
    'PERMISSION_DENIED': 'permission',
    'UNAUTHENTICATED': 'authentication',
    'INVALID_ARGUMENT': 'invalidRequest',
  };
  @override
  ModelError mappedError(
    Object? payload, [
    ModelError fallback = const ModelError('protocol'),
  ]) {
    if (payload is Map) {
      final message = payload['message'].toString().toLowerCase();
      if (errorCode(payload) == 'INVALID_ARGUMENT') {
        if (message.contains('thought_signature') ||
            message.contains('thought signature')) {
          return ContinuationRecovery(_flattenUnsigned);
        }
        if (message.contains('input token') && message.contains('limit')) {
          return ModelError('contextOverflow', httpStatus: fallback.httpStatus);
        }
      }
      if (errorCode(payload) == 'RESOURCE_EXHAUSTED') {
        final details = jsonEncode(payload['details']).toLowerCase();
        if (details.contains('quotafailure') &&
            (details.contains('perday') ||
                details.contains('per_day') ||
                details.contains('perproject') ||
                details.contains('per_project'))) {
          return ModelError('quotaExhausted', httpStatus: fallback.httpStatus);
        }
      }
    }
    return super.mappedError(payload, fallback);
  }

  List<Json> _flattenUnsigned(List<Json> history) {
    final items = <Json>[];
    final unsigned = <String>{};
    for (final m in history) {
      if (m['role'] == 'assistant' &&
          calls(m).isNotEmpty &&
          m['continuation']?['adapter'] != adapter) {
        final text = StringBuffer(m['preamble'] ?? '');
        for (final call in calls(m)) {
          unsigned.add(call['toolCallId']);
          text.write('[tool call ${call['name']} ${arguments(call)}]');
        }
        items.add({'role': 'assistant', 'text': text.toString()});
      } else if (m['role'] == 'tool' && unsigned.contains(m['toolCallId'])) {
        items.add({'role': 'user', 'text': '-> ${jsonEncode(m['result'])}'});
      } else {
        items.add(m);
      }
    }
    return items;
  }

  GeminiClient(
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
  String get adapter => 'gemini';
  @override
  String get countPath => 'models/${Uri.encodeComponent(model)}:countTokens';
  @override
  Json countBody(Json body) => {
    'generateContentRequest': {'model': 'models/$model', ...body},
  };
  @override
  int? tokenCount(Json response) => response['totalTokens'];
  @override
  String get path =>
      'models/${Uri.encodeComponent(model)}:${streaming ? 'streamGenerateContent?alt=sse' : 'generateContent'}';
  @override
  Map<String, String> get headers => {
    if (key.isNotEmpty) 'x-goog-api-key': key,
  };
  Json schema(Json value) => {
    for (final k in [
      'type',
      'description',
      'required',
      'enum',
      'minimum',
      'maximum',
      'minItems',
      'maxItems',
    ])
      if (value.containsKey(k)) k: value[k],
    if (value['properties'] is Map)
      'properties': {
        for (final e in (value['properties'] as Json).entries)
          e.key: schema(e.value),
      },
    if (value['items'] is Json) 'items': schema(value['items']),
  };
  Json? _thinkingConfig() {
    final level = thinkingEffort;
    final budget = thinkingBudget;
    final id = model.toLowerCase();
    if (level != null &&
        RegExp(r'^gemini-3(?:\.\d+)?-(pro|flash)(?:-|$)').hasMatch(id) &&
        !id.contains('-image') &&
        !id.contains('-tts')) {
      // The original Gemini 3 Pro accepts LOW and HIGH.
      final supported = level == 'medium' && id.startsWith('gemini-3-pro')
          ? 'high'
          : level;
      return {
        'includeThoughts': true,
        'thinkingLevel': supported.toUpperCase(),
      };
    }
    if (!RegExp(r'^gemini-2\.5-(pro|flash)(?:-|$)').hasMatch(id) ||
        RegExp(
          r'-(image|tts|native-audio|live|computer-use)(?:-|$)',
        ).hasMatch(id)) {
      return null;
    }
    final tokens =
        budget ??
        switch (thinkingLevel) {
          ThinkingLevel.off => 0,
          ThinkingLevel.low => 1024,
          ThinkingLevel.medium => 4096,
          ThinkingLevel.high => 8192,
        };
    if (tokens == 0 || tokens < -1) return null;
    final min = id.contains('-pro')
        ? 128
        : id.contains('-lite')
        ? 512
        : 0;
    return {
      'includeThoughts': true,
      'thinkingBudget': tokens == -1
          ? tokens
          : tokens.clamp(min, id.contains('-pro') ? 32768 : 24576),
    };
  }

  @override
  Json request(List<Json> messages, Map<String, Json> tools) {
    final contents = <Json>[];
    for (final m in messages) {
      final role = m['role'] == 'assistant' ? 'model' : 'user';
      if (contents.isEmpty || contents.last['role'] != role)
        contents.add({'role': role, 'parts': []});
      final parts = contents.last['parts'] as List;
      if (m['role'] == 'tool') {
        parts.add({
          'functionResponse': {
            'name': m['name'],
            'response': m['result'],
            if (m['providerId'] != null) 'id': m['providerId'],
          },
        });
        continue;
      }
      if (m['continuation']?['adapter'] == adapter) {
        parts.addAll(m['continuation']['data']);
        continue;
      }
      final text = m['preamble'] ?? m['text'];
      if (text != null && (text != '' || imageBlocks(m).isEmpty))
        parts.add({'text': text});
      for (final image in imageBlocks(m)) {
        parts.add({
          'inlineData': {'mimeType': image['mimeType'], 'data': image['data']},
        });
      }
      for (final c in calls(m)) {
        parts.add({
          'functionCall': {
            'name': c['name'],
            'args': c['arguments'],
            if (c['providerId'] != null) 'id': c['providerId'],
          },
        });
      }
    }
    return {
      'contents': contents,
      if (instructions != null)
        'systemInstruction': {
          'parts': [
            {'text': instructions},
          ],
        },
      'generationConfig': {
        if (maxOutputTokens != null) 'maxOutputTokens': maxOutputTokens,
        if (_thinkingConfig() case final Json config) 'thinkingConfig': config,
      },
      if (tools.isNotEmpty || webSearch)
        'tools': [
          if (webSearch) {'google_search': {}},
          if (tools.isNotEmpty)
            {
              'functionDeclarations': [
                for (final t in tools.entries)
                  {
                    'name': t.key,
                    'description': t.value['description'] ?? '',
                    'parameters': schema(t.value),
                  },
              ],
            },
        ],
      if (tools.isNotEmpty)
        'toolConfig': {
          'functionCallingConfig': {'mode': 'AUTO'},
        },
    };
  }

  @override
  Json structuredRequest(
    List<Json> messages,
    Map<String, Json> tools,
    Json outputSchema,
  ) {
    final body = request(messages, tools);
    return {
      ...body,
      'generationConfig': {
        ...body['generationConfig'] as Json,
        'responseMimeType': 'application/json',
        'responseJsonSchema': outputSchema,
      },
    };
  }

  @override
  Stream<ModelDelta> decode(Stream<Json> frames) async* {
    var index = 0, signed = false;
    final parts = <Json>[];
    final usage = <String, int>{};
    String? reason;
    await for (final frame in frames) {
      if (frame['modelVersion'] case final String model) {
        yield ResponseModelReported(model);
      }
      if (frame['usageMetadata'] case final Json reported) {
        // Frames may report different cumulative counters. Merge the raw
        // components before combining candidate output and thoughts.
        for (final key in const [
          'promptTokenCount',
          'cachedContentTokenCount',
          'candidatesTokenCount',
          'thoughtsTokenCount',
        ]) {
          if (reported[key] case final int count when count >= 0) {
            usage[key] = count;
          }
        }
        yield UsageReported({
          'inputTokens': usage['promptTokenCount'],
          if (usage['cachedContentTokenCount'] != null)
            'cachedInputTokens': usage['cachedContentTokenCount'],
          if (usage['thoughtsTokenCount'] != null)
            'reasoningTokens': usage['thoughtsTokenCount'],
          if (usage['candidatesTokenCount'] != null ||
              usage['thoughtsTokenCount'] != null)
            'outputTokens':
                (usage['candidatesTokenCount'] ?? 0) +
                (usage['thoughtsTokenCount'] ?? 0),
        });
      }
      if (frame['error'] != null) throw mappedError(frame['error']);
      for (final c in (frame['candidates'] as List? ?? []).where(
        (c) => (c['index'] ?? 0) == 0,
      )) {
        if (c['groundingMetadata'] case final Json metadata) {
          yield CitationReported('gemini', metadata);
        }
        for (final part in c['content']?['parts'] ?? []) {
          parts.add(part);
          signed |= part['thoughtSignature'] != null || part['thought'] == true;
          if (part['thought'] == true) {
            if (part['text'] case final String text when text.isNotEmpty) {
              yield ThinkingDelta(text);
            }
            continue;
          }
          if (part['text'] != null) yield TextDelta(part['text']);
          final call = part['functionCall'];
          if (call != null)
            yield CallFragment(
              index++,
              jsonEncode(call['args']),
              name: call['name'],
              id: call['id'],
            );
        }
        reason = c['finishReason'] ?? reason;
      }
      if (frame['promptFeedback']?['blockReason'] != null) reason = 'SAFETY';
    }
    if (reason != null)
      yield AttemptCompleted(
        switch (reason) {
          'STOP' => index > 0 ? 'toolUse' : 'endTurn',
          'MAX_TOKENS' => 'maxOutputTokens',
          'MALFORMED_FUNCTION_CALL' ||
          'UNEXPECTED_TOOL_CALL' => 'malformedToolCall',
          'SAFETY' ||
          'RECITATION' ||
          'BLOCKLIST' ||
          'PROHIBITED_CONTENT' ||
          'SPII' ||
          'IMAGE_SAFETY' ||
          'LANGUAGE' => 'contentFilter',
          _ => 'other',
        },
        reason,
        continuation: signed ? parts : null,
      );
  }
}
