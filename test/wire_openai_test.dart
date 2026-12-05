import 'dart:convert';
import 'package:flutter_agent_harness/runtime.dart';
import 'support/wire_parity.dart';
import 'package:test/test.dart';
import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/providers/openai_chat.dart';

void main() {
  runReadEditParity('openai', 'OPENAI', '/chat/completions', (
    text,
    name,
    args,
    step,
  ) {
    Json chunk(Json delta, [String? stop]) => {
      'choices': [
        {'index': 0, 'delta': delta, 'finish_reason': stop},
      ],
    };
    final raw = jsonEncode(args);
    return [
      if (text.isNotEmpty) chunk({'content': text}),
      if (name != null) ...[
        chunk({
          'tool_calls': [
            {
              'index': 1,
              'id': 'call$step',
              'type': 'function',
              'function': {'name': name, 'arguments': raw.substring(0, 1)},
            },
          ],
        }),
        chunk({
          'tool_calls': [
            {
              'index': 1,
              if (step != 2) 'id': 'call$step',
              'function': {'name': name, 'arguments': raw.substring(1)},
            },
          ],
        }),
      ],
      chunk({}, name == null ? 'stop' : 'tool_calls'),
      {
        'choices': [],
        'usage': {'prompt_tokens': 1000 + 100 * step, 'completion_tokens': 50},
      },
    ];
  });
  for (final conflict in ['name', 'id']) {
    test(
      'a changed tool $conflict at the same index rejects the attempt',
      () async {
        final client = OpenAiChatClient(
          'fixture',
          'fixture',
          (p, h, b, s, c) => const Stream.empty(),
          true,
          null,
        );
        Json chunk(String? name, String id, String arguments) => {
          'choices': [
            {
              'delta': {
                'tool_calls': [
                  {
                    'index': 1,
                    'id': id,
                    'function': {
                      if (name != null) 'name': name,
                      'arguments': arguments,
                    },
                  },
                ],
              },
            },
          ],
        };
        final frames = Stream.fromIterable([
          chunk('search_text', 'a', '{'),
          chunk(
            conflict == 'name' ? 'edit_file' : null,
            conflict == 'id' ? 'b' : 'a',
            '}',
          ),
        ]);
        await expectLater(
          client.decode(frames).drain<void>(),
          throwsA(isA<ModelError>().having((e) => e.kind, 'kind', 'protocol')),
        );
      },
    );
  }
}
