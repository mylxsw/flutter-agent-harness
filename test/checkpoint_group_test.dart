import 'package:flutter_agent_harness/harness.dart';
import 'package:flutter_agent_harness/providers/gemini.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleStore;

void main() {
  for (final (stop, signed, ids, mode) in [
    ('A', true, true, 'deadline'),
    ('B', true, true, 'deadline'),
    ('B', true, false, 'deadline'),
    ('B', false, false, 'deadline'),
    ('B', true, false, 'stall'),
    ('B', true, true, 'cancel'),
    ('A', true, false, 'cancel'),
    ('B', true, false, 'interrupt'),
  ]) {
    test('Gemini $mode at $stop, signed=$signed, ids=$ids', () async {
      final db = ExampleStore(), executed = <String>[], requests = <Json>[];
      final sessions = Sessions(db);
      final repository = sessions.session(await sessions.create());
      final parts = [
        {'text': 'preamble'},
        for (final id in ['A', 'B'])
          {
            if (signed) 'thoughtSignature': 'signed-$id',
            'functionCall': {
              'name': 'post',
              'args': {'value': id},
              if (ids) 'id': id,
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
      final token = Cancellation();
      var now = DateTime.utc(2040), stops = 0;
      db.beforeCommit = (batch) async {
        if ((mode == 'deadline' || mode == 'cancel') &&
            stops < 2 &&
            batch.rows.any(
              (e) =>
                  e['type'] == 'toolStarted' && e['arguments']['value'] == stop,
            )) {
          now = now.add(const Duration(minutes: 2));
          stops++;
        }
      };
      final rounds = mode == 'interrupt' ? 2 : 3;
      for (var i = 0; i < rounds; i++) {
        final session = DurableSession.stored(repository);
        try {
          final fresh =
              (mode == 'cancel' && i == 2) || (mode == 'interrupt' && i == 1);
          if (mode == 'cancel' && i == 2) await session.cancelPaused('cancel');
          final result = await session.submit(
            'req$i',
            i == 0
                ? 'go'
                : fresh
                ? 'again'
                : '',
            null,
            (_) async => true,
            client: client,
            clock: () => now,
            deadline: now.add(const Duration(minutes: 1)),
            resume: i > 0 && !fresh,
            stallRepeat: mode == 'stall' ? 1 : null,
            cancel: i == 0 ? token : null,
            tools: {
              'post': Tool((args) {
                executed.add(args['value']);
                if (mode == 'interrupt') token.cancel();
                return {'status': 'ok', 'id': args['value']};
              }),
            },
          );
          expect(
            result.status,
            mode == 'interrupt' && i == 0
                ? 'cancelled'
                : i < rounds - 1
                ? 'paused'
                : 'completed',
          );
        } finally {
          await session.close();
        }
      }
      expect(
        executed,
        mode == 'cancel'
            ? (stop == 'A' ? [] : ['A'])
            : mode == 'interrupt'
            ? ['A']
            : ['A', 'B'],
      );
      expect(requests, hasLength(2));
      final contents = requests.last['contents'] as List;
      if (mode == 'interrupt') {
        expect(contents[1]['parts'].single['text'], contains('preamble'));
        expect(contents[1]['parts'].single['text'], contains('post'));
      } else {
        expect(contents, hasLength(3));
        expect(contents[1], {'role': 'model', 'parts': parts});
        expect(
          (contents[2]['parts'] as List)
              .where((p) => p['functionResponse'] != null)
              .map((p) => p['functionResponse']['id']),
          ids ? ['A', 'B'] : [null, null],
        );
        if (mode == 'cancel')
          expect(
            contents[2]['parts'][1]['functionResponse']['response']['status'],
            'cancelled',
          );
      }
      final writer = await repository.open();
      try {
        final replay = Transcript.fold(writer.rows).modelHistory(
          restoreContinuation: (e) =>
              writer.continuations.read(e, client.adapter),
        );
        if (mode != 'interrupt') expect(replay[1]['preamble'], 'preamble');
        expect(replay.removeLast()['text'], 'done');
        expect(client.request(replay, {})['contents'], contents);
      } finally {
        await writer.close();
      }
    });
  }
}
