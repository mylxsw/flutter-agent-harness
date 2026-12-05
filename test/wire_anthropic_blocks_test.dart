import 'package:flutter_agent_harness/providers/anthropic.dart'; // adapter:anthropic
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/model.dart';
import 'package:test/test.dart';

void main() {
  test(
    'message_stop cannot authorize an unfinished Anthropic tool block',
    () async {
      final client = AnthropicClient(
        'fixture',
        'fake',
        (p, h, b, s, c) => Stream.fromIterable([
          {
            'type': 'content_block_start',
            'index': 0,
            'content_block': {
              'type': 'tool_use',
              'id': 'call',
              'name': 'effect',
            },
          },
          {
            'type': 'content_block_delta',
            'index': 0,
            'delta': {'type': 'input_json_delta', 'partial_json': '{}'},
          },
          {
            'type': 'message_delta',
            'delta': {'stop_reason': 'tool_use'},
            'usage': {'output_tokens': 2},
          },
          {'type': 'message_stop'},
        ]),
        true,
        null,
      );
      var executions = 0;
      final log = MemoryLog();
      final response = await Run(
        log: log,
        client: client,
        maxTurns: 1,
        tools: {
          'effect': Tool((_) {
            executions++;
            return {};
          }),
        },
      ).execute('check');
      expect(executions, 0);
      expect(response, 'failed');
    },
  );
  test(
    'cache reads and writes are included in normalized Anthropic input usage',
    () async {
      final client = AnthropicClient(
        'fixture',
        'fake',
        (p, h, b, s, c) => Stream.fromIterable([
          {
            'type': 'message_start',
            'message': {
              'usage': {
                'input_tokens': 100,
                'cache_creation_input_tokens': 40,
                'cache_read_input_tokens': 60,
              },
            },
          },
          {
            'type': 'content_block_delta',
            'index': 0,
            'delta': {'type': 'text_delta', 'text': 'hello'},
          },
          {
            'type': 'message_delta',
            'delta': {'stop_reason': 'end_turn'},
            'usage': {'output_tokens': 5},
          },
          {'type': 'message_stop'},
        ]),
        true,
        null,
      );
      final result = ResponseAssembler();
      await for (final e in client.stream([], {}, Cancellation())) {
        result.add(e);
      }
      expect(result.usage, containsPair('inputTokens', 200));
      expect(result.usage, containsPair('cachedInputTokens', 60));
      expect(result.usage, containsPair('cacheWriteTokens', 40));
    },
  );
}
