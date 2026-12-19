import 'package:flutter_agent_harness/harness.dart';
import 'package:flutter_agent_harness/providers/gemini.dart';
import 'package:flutter_agent_harness/providers/openai_chat.dart';
import 'package:flutter_agent_harness/providers/openai_responses.dart';
import 'package:flutter_agent_harness/providers/anthropic.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleStore;

void main() {
  for (final (stop, signed, ids, mode) in [
    ('A', true, true, 'deadline'),
    ('B', true, true, 'deadline'),
    ('B', true, true, 'expiredReplay'),
    ('B', true, false, 'deadline'),
    ('B', false, false, 'deadline'),
    ('B', true, false, 'stall'),
    ('B', true, true, 'cancel'),
    ('A', true, false, 'cancel'),
    ('B', true, false, 'interrupt'),
    ('A', true, true, 'approvalCrash'),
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
        if (mode == 'approvalCrash' &&
            batch.rows.any((e) => e['type'] == 'approvalDecided')) {
          throw StateError('lost approval');
        }
        if (const {'deadline', 'cancel', 'expiredReplay'}.contains(mode) &&
            stops < (mode == 'expiredReplay' ? 1 : 2) &&
            batch.rows.any(
              (e) =>
                  e['type'] == 'toolStarted' && e['arguments']['value'] == stop,
            )) {
          now = now.add(const Duration(minutes: 2));
          stops++;
        }
      };
      final rounds = mode == 'interrupt' || mode == 'approvalCrash' ? 2 : 3;
      for (var i = 0; i < rounds; i++) {
        final session = DurableSession.stored(repository);
        try {
          final fresh =
              (mode == 'cancel' && i == 2) || (mode == 'interrupt' && i == 1);
          if (mode == 'cancel' && i == 2) await session.cancelPaused('cancel');
          if (mode == 'approvalCrash' && i == 1) {
            db.beforeCommit = null;
            expect(await session.recover(), isTrue);
          }
          final submitted = session.submit(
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
            deadline: mode == 'expiredReplay' && i == 1
                ? now
                : now.add(const Duration(minutes: 1)),
            resume: i > 0 && !fresh,
            stallRepeat: mode == 'stall' ? 1 : null,
            cancel: i == 0 ? token : null,
            tools: {
              'post': Tool((args) {
                executed.add(args['value']);
                if (mode == 'interrupt') token.cancel();
                return {'status': 'ok', 'id': args['value']};
              }, diff: mode == 'approvalCrash' ? (_) => 'diff' : null),
            },
          );
          if (mode == 'approvalCrash' && i == 0) {
            await expectLater(submitted, throwsStateError);
            continue;
          }
          final result = await submitted;
          if (mode == 'expiredReplay' && i == 1) {
            expect(requests, hasLength(1));
            expect(executed, ['A']);
            final pause = (await session.read()).pause!;
            expect(pause['reason'], 'deadline');
            final next = pause['checkpoint']['next'];
            expect(next['kind'], 'toolCalls');
            expect(next['calls'].map((call) => call['providerId']), ['B']);
          }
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
            : mode == 'interrupt' || mode == 'approvalCrash'
            ? ['A']
            : ['A', 'B'],
      );
      expect(requests, hasLength(2));
      final contents = requests.last['contents'] as List;
      if (mode == 'approvalCrash') {
        expect(contents[1]['parts'], [
          parts.first,
          {'functionCall': parts[1]['functionCall']},
        ]);
        expect(contents[2]['parts'].single['functionResponse']['id'], 'A');
      } else if (mode == 'interrupt') {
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
        if (!ids && mode == 'deadline') {
          _verifyRequiredIds(replay);
          final legacy = Transcript.fold([
            for (final row in writer.rows)
              Map<String, dynamic>.of(row)..remove('providerId'),
          ]).modelHistory();
          _verifyRequiredIds(legacy);
        }
      } finally {
        await writer.close();
      }
    });
  }
}

void _verifyRequiredIds(List<Json> replay) {
  final ids = replay
      .where((m) => m['role'] == 'tool')
      .map((m) => m['toolCallId'])
      .toList();
  expect(ids.toSet(), hasLength(2));
  final chat =
      OpenAiChatClient(
            'fixture',
            '',
            (_, _, _, _, _) async* {},
            false,
            128,
          ).request(replay, {})['messages']
          as List;
  expect((chat[1]['tool_calls'] as List).map((c) => c['id']), ids);
  expect(
    chat.where((m) => m['role'] == 'tool').map((m) => m['tool_call_id']),
    ids,
  );
  final responses =
      OpenAiResponsesClient(
            'fixture',
            '',
            (_, _, _, _, _) async* {},
            false,
            128,
          ).request(replay, {})['input']
          as List;
  for (final kind in ['function_call', 'function_call_output']) {
    expect(
      responses.where((m) => m['type'] == kind).map((c) => c['call_id']),
      ids,
    );
  }
  final anthropic =
      AnthropicClient(
            'fixture',
            '',
            (_, _, _, _, _) async* {},
            false,
            128,
          ).request(replay, {})['messages']
          as List;
  expect(
    (anthropic[1]['content'] as List)
        .where((m) => m['type'] == 'tool_use')
        .map((m) => m['id']),
    ids,
  );
  expect((anthropic[2]['content'] as List).map((m) => m['tool_use_id']), ids);
}
