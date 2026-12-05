import 'dart:io';
import 'package:flutter_agent_harness/http_io.dart';
import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/providers/openai_chat.dart'; // adapter:openai
import 'package:flutter_agent_harness/runtime.dart';
import 'package:test/test.dart';

void main() {
  test(
    'a quota exhaustion response is fatal and does not expose the provider error body',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        await req.drain<void>();
        req.response.statusCode = 429;
        req.response.write(
          '{"error":{"code":"insufficient_quota","message":"credential-sensitive"}}',
        );
        await req.response.close();
      });
      final client = OpenAiChatClient(
        'fixture',
        'fixture',
        ioTransport('http://127.0.0.1:${server.port}'),
        true,
        null,
      );
      await expectLater(
        client.stream([], {}, Cancellation()),
        emitsError(
          isA<ModelError>()
              .having((e) => e.kind, 'kind', 'quotaExhausted')
              .having((e) => e.retryable, 'retryable', false)
              .having(
                (e) => e.toString(),
                'message',
                isNot(contains('credential-sensitive')),
              ),
        ),
      );
    },
  );
}
