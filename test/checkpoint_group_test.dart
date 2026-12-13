import 'package:flutter_agent_harness/harness.dart';
import 'package:flutter_agent_harness/providers/gemini.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleStore;

void main() {
  for (final stop in ['A', 'B']) {
    test('Gemini resumes one signed group after two pauses at $stop', () async {
      final db = ExampleStore(), executed = <String>[], requests = <Json>[];
      final sessions = Sessions(db);
      final repository = sessions.session(await sessions.create());
      final parts = [
        {'text': 'preamble'},
        for (final id in ['A', 'B'])
          {
            'thoughtSignature': 'signed-$id',
            'functionCall': {
              'name': 'post',
              'args': {'value': id},
              'id': id,
            },
          },
      ];
      final client = GeminiClient(
        'fixture',
        '',
        (path, headers, body, stream, cancel) async* {
          requests.add(body);
          yield {
            'candidates': [
              {
                'content': {
                  'parts': requests.length == 1
                      ? parts
                      : [
                          {'text': 'done'},
                        ],
                },
                'finishReason': 'STOP',
              },
            ],
          };
        },
        false,
        128,
      );
      var now = DateTime.utc(2040), stops = 0;
      db.beforeCommit = (batch) async {
        if (stops < 2 &&
            batch.rows.any(
              (e) => e['type'] == 'toolStarted' && e['providerId'] == stop,
            )) {
          now = now.add(const Duration(minutes: 2));
          stops++;
        }
      };
      for (var i = 0; i < 3; i++) {
        final session = DurableSession.stored(repository);
        try {
          final result = await session.submit(
            'req$i',
            i == 0 ? 'go' : '',
            null,
            (_) async => true,
            client: client,
            clock: () => now,
            deadline: now.add(const Duration(minutes: 1)),
            resume: i > 0,
            tools: {
              'post': Tool((args) {
                executed.add(args['value']);
                return {'status': 'ok', 'id': args['value']};
              }),
            },
          );
          expect(result.status, i < 2 ? 'paused' : 'completed');
        } finally {
          await session.close();
        }
      }
      expect(executed, ['A', 'B']);
      expect(requests, hasLength(2));
      final contents = requests.last['contents'] as List;
      expect(contents, hasLength(3));
      expect(contents[1], {'role': 'model', 'parts': parts});
      expect(
        (contents[2]['parts'] as List).map((p) => p['functionResponse']['id']),
        ['A', 'B'],
      );
      final writer = await repository.open();
      try {
        final replay = Transcript.fold(writer.rows).modelHistory(
          restoreContinuation: (e) =>
              writer.continuations.read(e, client.adapter),
        );
        expect(replay[1]['preamble'], 'preamble');
        expect(replay.removeLast()['text'], 'done');
        expect(client.request(replay, {})['contents'], contents);
      } finally {
        await writer.close();
      }
    });
  }
}
