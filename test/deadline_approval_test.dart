import 'dart:async';

import 'package:flutter_agent_harness/runtime.dart';
import 'package:test/test.dart';

void main() {
  test(
    'an approval received after the deadline pauses before applying the write',
    () async {
      final log = MemoryLog();
      var now = DateTime.utc(2030), writes = 0;
      final run = Run(
        log: log,
        clock: () => now,
        deadline: now.add(const Duration(seconds: 10)),
        model: (history, tools) async => history.last['role'] == 'tool'
            ? Reply.answer('done')
            : Reply.call('edit', {}),
        tools: {
          'edit': Tool((_) {
            writes++;
            return {'status': 'ok'};
          }, diff: (_) => '+new'),
        },
        approve: (_) async {
          now = now.add(const Duration(seconds: 20));
          return true;
        },
      );
      expect(await run.execute('edit'), 'paused');
      expect(writes, 0);
      expect(log.events.where((e) => e['type'] == 'toolStarted'), isEmpty);
      expect(log.events.last['checkpoint']['next']['kind'], 'toolCalls');
    },
  );
  test(
    'deadline during inventory refresh preserves ordered pending calls',
    () async {
      final entered = Completer<void>(), release = Completer<void>();
      final pending = <Json>[
        for (final id in ['first', 'second'])
          {
            'name': 'post',
            'toolCallId': id,
            'arguments': {'value': id},
          },
      ];
      final log = MemoryLog(), actions = <String>[];
      var now = DateTime.utc(2030), requests = 0;
      final deadline = now.add(const Duration(seconds: 1));
      final tools = {
        'post': Tool((args) {
          actions.add(args['value'] as String);
          return {'status': 'ok'};
        }),
      };
      final attempt = Run(
        log: log,
        resumed: true,
        clock: () => now,
        deadline: deadline,
        checkpointCalls: pending,
        checkpointTaskRole: (call) =>
            call['toolCallId'] == 'second' ? 'fixture-role' : null,
        policy: _RefreshingPolicy(() async {
          entered.complete();
          await release.future;
        }),
        tools: tools,
        model: (_, _) async {
          requests++;
          return Reply.answer('unexpected');
        },
      ).execute('');
      await entered.future;
      now = deadline;
      release.complete();
      expect(await attempt, 'paused');
      expect(actions, isEmpty);
      expect(requests, 0);
      expect(log.events.where((row) => row['type'] == 'toolStarted'), isEmpty);
      final pause = log.events.last;
      expect(pause['reason'], 'deadline');
      expect(pause['checkpoint']['taskRoleBindings'], {
        'second': 'fixture-role',
      });
      final next = pause['checkpoint']['next'] as Json;
      expect(next['kind'], 'toolCalls');
      expect(next['toolCallIds'], ['first', 'second']);
      expect(next['calls'], pending);

      final resumed = await Run(
        log: MemoryLog(),
        resumed: true,
        clock: () => now,
        deadline: now.add(const Duration(minutes: 1)),
        checkpointCalls: (next['calls'] as List).cast<Json>(),
        tools: tools,
        model: (history, _) async {
          requests++;
          expect(
            history
                .where((row) => row['role'] == 'tool')
                .map((row) => row['toolCallId']),
            ['first', 'second'],
          );
          return Reply.answer('done');
        },
      ).execute('');
      expect(resumed, 'completed');
      expect(actions, ['first', 'second']);
      expect(requests, 1);
    },
  );
}

final class _RefreshingPolicy implements PolicyGate, ModelToolPolicy {
  _RefreshingPolicy(this._refresh);

  final Future<void> Function() _refresh;

  @override
  Future<void> refreshModelToolRules() => _refresh();

  @override
  bool get filterModelTools => true;

  @override
  bool mayAdvertise(String name, Tool tool) => true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
