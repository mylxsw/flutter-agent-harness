import 'package:flutter_agent_harness/providers/anthropic.dart'; // adapter:anthropic
import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:test/test.dart';

void main() {
  test(
    'a rate-limit event inside an established stream retains its retry disposition',
    () async {
      final client = AnthropicClient(
        'fixture',
        'fixture',
        (p, h, b, s, c) => Stream.value({
          'type': 'error',
          'error': {'type': 'rate_limit_error', 'message': 'raw provider text'},
        }),
        true,
        null,
      );
      await expectLater(
        client.stream([], {}, Cancellation()),
        emitsError(
          isA<ModelError>()
              .having((e) => e.kind, 'kind', 'rateLimited')
              .having((e) => e.retryable, 'retryable', true),
        ),
      );
    },
  );
}
