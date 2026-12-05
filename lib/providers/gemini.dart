import 'dart:convert';
import '../runtime.dart';
import '../model.dart';
import '../http_transport.dart';

class GeminiClient extends WireClient {
  @override
  Map<String, String> get errorKinds => const {
    'RESOURCE_EXHAUSTED': 'rateLimited',
    'UNAVAILABLE': 'overloaded',
    'DEADLINE_EXCEEDED': 'timeout',
    'PERMISSION_DENIED': 'permission',
    'UNAUTHENTICATED': 'authentication',
    'INVALID_ARGUMENT': 'invalidRequest',
  };
  GeminiClient(
    super.model,
    super.key,
    super.transport,
    super.streaming,
    super.maxOutputTokens,
  );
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
  Map<String, String> get headers => {'x-goog-api-key': key};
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
      if (text != null) parts.add({'text': text});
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
      'generationConfig': {'maxOutputTokens': maxOutputTokens ?? 8192},
      'tools': [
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
      'toolConfig': {
        'functionCallingConfig': {'mode': 'AUTO'},
      },
    };
  }

  @override
  Stream<ModelDelta> decode(Stream<Json> frames) async* {
    var index = 0, signed = false;
    final parts = <Json>[];
    String? reason;
    await for (final frame in frames) {
      if (frame['error'] != null) throw mappedError(errorCode(frame['error']));
      final usage = frame['usageMetadata'];
      if (usage != null)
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
      for (final c in (frame['candidates'] as List? ?? []).where(
        (c) => (c['index'] ?? 0) == 0,
      )) {
        for (final part in c['content']?['parts'] ?? []) {
          parts.add(part);
          signed |= part['thoughtSignature'] != null || part['thought'] == true;
          if (part['thought'] == true) continue;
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
