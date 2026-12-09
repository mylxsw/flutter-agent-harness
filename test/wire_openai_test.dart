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

  group('streamed tool arguments', () {
    final client = OpenAiChatClient(
      'fixture',
      '',
      (p, h, b, s, c) => const Stream.empty(),
      true,
      null,
    );
    Json frame({int slot = 1, String? arg, bool start = false}) => {
      'choices': [
        {
          'delta': {
            if (arg != null)
              'tool_calls': [
                {
                  'index': slot,
                  if (start) 'id': 'call$slot',
                  'function': {if (start) 'name': 'effect', 'arguments': arg},
                },
              ],
          },
          if (arg == null) 'finish_reason': 'tool_calls',
        },
      ],
    };

    for (final (label, args, expected, error) in [
      (
        'full object after placeholder',
        ['{}', '{"command": "pwd"}'],
        {'command': 'pwd'},
        null,
      ),
      (
        'split object after placeholder',
        [' {} ', '', ' {"com', 'mand": "pwd"}'],
        {'command': 'pwd'},
        null,
      ),
      ('empty object after placeholder', ['{}', '{}'], {}, null),
      ('empty object alone', ['{}'], {}, null),
      ('full object after empty metadata', ['', '{"a": 1}'], {'a': 1}, null),
      (
        'malformed continuation',
        ['{}', 'garbage'],
        {},
        {'code': 'invalidJson', 'raw': '{}garbage'},
      ),
    ]) {
      test(label, () async {
        final events = await client
            .decode(
              Stream.fromIterable([
                for (final (index, arg) in args.indexed)
                  frame(arg: arg, start: index == 0),
                frame(),
              ]),
            )
            .toList();
        final first = events.first as CallFragment;
        expect(
          (first.name, first.id, first.arguments),
          ('effect', 'call1', ''),
        );
        final assembler = ResponseAssembler();
        events.forEach(assembler.add);
        final call = assembler.finish().calls.single;
        expect(call.arguments, expected);
        expect(call.argumentsError, error);
      });
    }

    test(
      'pending empty objects are tracked per tool call until the stream ends',
      () async {
        final events = await client
            .decode(
              Stream.fromIterable([
                frame(slot: 1, arg: '{}', start: true),
                frame(slot: 2, arg: '{}', start: true),
                frame(slot: 1, arg: ''),
                frame(slot: 2, arg: '{"a": 1}'),
              ]),
            )
            .toList();
        expect(
          events.whereType<CallFragment>().map(
            (event) => (event.index, event.arguments),
          ),
          [(1, ''), (2, ''), (2, '{"a": 1}'), (1, '{}')],
        );
        expect(events.whereType<AttemptCompleted>(), isEmpty);
      },
    );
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
