import 'dart:convert';
import 'dart:io';
import 'runtime.dart';

class OpenAiModel {
  final String model;
  final Future<Json> Function(Json) request;
  OpenAiModel(this.model, this.request);
  factory OpenAiModel.environment([Map<String, String>? environment]) {
    final config = environment ?? Platform.environment;
    final key = config['OPENAI_API_KEY'];
    if (key == null || key.isEmpty)
      throw StateError('Set OPENAI_API_KEY for live mode');
    final base = Uri.parse(
      config['OPENAI_BASE_URL'] ?? 'https://api.openai.com/v1',
    );
    final localHttp =
        base.scheme == 'http' &&
        (InternetAddress.tryParse(base.host)?.isLoopback ?? false);
    if ((base.scheme != 'https' && !localHttp) ||
        base.host.isEmpty ||
        base.userInfo.isNotEmpty ||
        base.hasQuery ||
        base.hasFragment) {
      throw FormatException(
        'OPENAI_BASE_URL must be an HTTPS API base URL without credentials, query or fragment (HTTP is supported on loopback)',
      );
    }
    final segments = base.pathSegments.toList();
    while (segments.isNotEmpty && segments.last.isEmpty) {
      segments.removeLast();
    }
    final endpoint = base.replace(
      pathSegments: [...segments, 'chat', 'completions'],
    );
    return OpenAiModel(config['OPENAI_MODEL'] ?? 'gpt-4.1-mini', (body) async {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 30);
      try {
        final req = await client.postUrl(endpoint);
        req.followRedirects = false;
        req.headers.set('Authorization', 'Bearer $key');
        req.headers.contentType = ContentType.json;
        req.add(utf8.encode(jsonEncode(body)));
        final response = await req.close().timeout(const Duration(minutes: 2));
        if (response.statusCode != 200)
          throw HttpException('OpenAI returned HTTP ${response.statusCode}');
        return jsonDecode(await response.transform(utf8.decoder).join())
            as Json;
      } finally {
        client.close(force: true);
      }
    });
  }
  Future<Reply> call(List<Json> history, Map<String, Json> tools) async {
    final messages = [
      for (final m in history)
        switch (m['role']) {
          'assistant' when m['text'] == null => {
            'role': 'assistant',
            'tool_calls': [
              for (final call in (m['calls'] as List? ?? [m]))
                {
                  'id': call['providerId'],
                  'type': 'function',
                  'function': {
                    'name': call['name'],
                    'arguments': jsonEncode(call['arguments']),
                  },
                },
            ],
          },
          'tool' => {
            'role': 'tool',
            'tool_call_id': m['providerId'],
            'content': jsonEncode(m['result']),
          },
          _ => {'role': m['role'], 'content': m['text']},
        },
    ];
    final response = await request({
      'model': model,
      'messages': messages,
      'parallel_tool_calls': false,
      'tools': [
        for (final e in tools.entries)
          {
            'type': 'function',
            'function': {
              'name': e.key,
              if (e.value['description'] != null)
                'description': e.value['description'],
              'parameters': e.value,
              'strict': false,
            },
          },
      ],
    });
    final choices = (response['choices'] as List).cast<Json>();
    final choice = choices.firstWhere(
      (c) => c['index'] == 0,
      orElse: () {
        if (choices.isNotEmpty && choices.first['index'] == null)
          return choices.first;
        throw FormatException('Missing response choice at index 0');
      },
    );
    final message = choice['message'];
    switch (choice['finish_reason']) {
      case 'stop':
        return Reply.answer(message['content'] as String);
      case 'tool_calls':
        return Reply.calls([
          for (final call in message['tool_calls'])
            RequestedTool(
              call['function']['name'],
              jsonDecode(call['function']['arguments']) as Json,
              providerId: call['id'] as String,
            ),
        ]);
      default:
        return Reply.incomplete('Provider stopped: ${choice['finish_reason']}');
    }
  }
}
