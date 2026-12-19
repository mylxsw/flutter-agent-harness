import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';

Stream<Json> noWire(
  String _,
  Map<String, String> _,
  Json _,
  bool _,
  Cancellation _,
) => throw StateError('Unexpected request');

Future<String> thoughts(WireClient client, List<Json> frames) async =>
    (await client
            .decode(Stream.fromIterable(frames))
            .where((delta) => delta is ThinkingDelta)
            .cast<ThinkingDelta>()
            .map((delta) => delta.text)
            .toList())
        .join();

void expectHostToolOptions(WireClient client) {
  final request = client.request([], {});
  expect(
    request.keys,
    isNot(contains(anyOf('tools', 'toolConfig', 'parallel_tool_calls'))),
  );
  expect(
    client.request([], {
      'lookup': {'type': 'object'},
    }),
    contains('tools'),
  );
}
