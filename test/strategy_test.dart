import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';

import '../example/portable.dart' show ExampleStore;

final _policy = GraphPolicy(
  {
    'work': GraphRole(
      revision: '1',
      inputs: {},
      outputs: {
        'result': GraphPort('text', {'aggregate', 'join'}),
      },
      units: 1,
    ),
    'join': GraphRole(
      revision: '1',
      inputs: {'approved': 'text'},
      outputs: {
        'result': GraphPort('text', {'aggregate'}),
      },
      units: 1,
    ),
  },
  maxBudget: 20,
  maxParallel: 4,
);

const _revisions = {'lead': '1', 'a': '1', 'b': '1', 'review': '1'};
const _team = {
  'mode': 'team',
  'members': ['a', 'b'],
  'reviewer': 'review',
};
const _supervisor = {
  'members': ['a', 'b'],
  'controller': 'lead',
};
const _swarm = {
  'members': ['a', 'b'],
  'entry': 'a',
  'maxHandoffs': 1,
  'handoffs': {
    'a': ['b'],
  },
};

Json _manifest(String mode, [Json? step, bool compose = false]) => {
  'version': 2,
  'strategy': mode,
  'deadlineMs': 10000,
  'budget': 15,
  'parallel': 2,
  'snapshot': <String, String>{},
  'tasks': [
    {
      'id': 'item',
      'role': 'work',
      'inputs': <String, String>{},
      if (step != null) 'strategy': step,
    },
    if (compose)
      {
        'id': 'joined',
        'role': 'join',
        'inputs': {'approved': 'item.result'},
      },
  ],
  'aggregate': [compose ? 'joined.result' : 'item.result'],
};

Json _answer(String action, [Json fields = const {}]) => {
  'action': action,
  ...fields,
};

void main() {
  late Directory directory;
  setUp(
    () => directory = Directory.systemTemp.createTempSync('strategy-test-'),
  );
  tearDown(() => directory.deleteSync(recursive: true));

  GraphStore store([
    StrategyWorker? worker,
    StrategyAuthority? authority,
    GraphCheckpoint? checkpoint,
  ]) => GraphStore(
    directory,
    _policy,
    {
      'work': (_) async => {'result': 'workflow'},
      'join': (work) async => {'result': work.inputs['approved']!},
    },
    checkpoint: checkpoint,
    strategyAuthority:
        authority ??
        (worker == null ? null : StrategyAuthority(_revisions, worker)),
  );

  String value(Json result) => result['aggregate'][0]['value'] as String;
  Json task(Json result) => result['tasks']['item'] as Json;

  for (final (mode, composed, lastReceipt, budget, corrupt) in [
    ('supervisor', false, true, 5, false),
    ('supervisor', false, true, 5, true),
    ('supervisor', false, false, 5, false),
    ('team', false, true, 6, false),
    ('team', true, true, 7, false),
  ]) {
    test(
      'restart from $mode receipts (composed=$composed, final=$lastReceipt, corrupt=$corrupt)',
      () async {
        var calls = 0;
        final runner = store(
          (request) async {
            calls++;
            return switch (request.phase) {
              'assign' => _answer('assign', {
                'member': 'a',
                'instructions': 'Draft',
              }),
              'discover' => _answer('claim'),
              'work' => _answer('submit', {
                'outputs': {'result': 'draft'},
              }),
              'review' when mode == 'supervisor' => _answer('finalize', {
                'version': 1,
                'outputs': {'result': 'final'},
              }),
              _ => _answer('approve'),
            };
          },
          null,
          (point, _) async {
            if (point == 'afterStrategyReceipt' &&
                calls == (lastReceipt ? 3 : 2)) {
              throw StateError('Simulated process interruption');
            }
          },
        );
        final manifest = _manifest(
          composed ? 'workflow' : mode,
          mode == 'supervisor' ? _supervisor : _team,
          composed,
        )..['budget'] = budget;
        final interrupted = await runner.runPlan('run', manifest);
        expect(interrupted['state'], 'incomplete');
        if (mode == 'supervisor') {
          // Keep precisely the prefix that would survive a process exit
          // inside the checkpoint, before Run records its caught error.
          final session = task(interrupted)['session'];
          final journal = File(
            '${directory.path}/run/workers/$session/events.jsonl',
          );
          final lines = journal.readAsLinesSync();
          final last = lines.lastIndexWhere(
            (line) => (jsonDecode(line) as Json)['type'] == 'strategyReceipt',
          );
          expect(last, greaterThanOrEqualTo(0));
          if (corrupt) {
            final row = jsonDecode(lines[last]) as Json;
            lines[last] = jsonEncode(row..['input'] = 'invalid binding');
          }
          journal.writeAsStringSync('${lines.take(last + 1).join('\n')}\n');
        }

        // Reopen without a strategy executor. Recorded decisions can finish
        // the same attempt even though no new model calls are authorized.
        final reopened = store();
        if (corrupt) {
          await expectLater(reopened.resume('run'), throwsFormatException);
          expect(calls, 3);
          return;
        }
        final result = await reopened.resume('run');
        expect(task(result)['attempt'], 1);
        expect(calls, lastReceipt ? 3 : 2);
        if (lastReceipt) {
          expect(value(result), mode == 'supervisor' ? 'final' : 'draft');
          expect(result['budget'], {
            'charged': budget,
            'reserved': 0,
            'limit': budget,
          });
          expect(value(await reopened.status('run')), value(result));
        } else {
          expect(task(result)['status'], 'budget');
          expect(result['budget']['reserved'], 5);
          expect(result['aggregate'], isNull);
        }
      },
    );
  }

  for (final (prefix, expire) in [
    ('strategyReceipt', false),
    ('strategyStopped', false),
    ('modelResponded', false),
    ('runFinished', false),
    ('modelResponded', true),
  ]) {
    test('cancelled final decision from $prefix (expired=$expire)', () async {
      final signal = Cancellation();
      var calls = 0;
      final runner = store(
        (request) async {
          calls++;
          return switch (request.phase) {
            'assign' => _answer('assign', {
              'member': 'a',
              'instructions': 'Draft',
            }),
            'work' => _answer('submit', {
              'outputs': {'result': 'draft'},
            }),
            _ => _answer('finalize', {
              'version': 1,
              'outputs': {'result': 'final'},
            }),
          };
        },
        null,
        (point, _) async {
          if (point == 'afterStrategyReceipt' && calls == 3) signal.cancel();
        },
      );
      final cancelled = await runner.runPlan(
        'run',
        _manifest('supervisor', _supervisor)
          ..['budget'] = 5
          ..['deadlineMs'] = expire ? 1500 : 10000,
        cancellation: signal,
      );
      expect(cancelled['stopReason'], 'cancelled');
      expect(cancelled['aggregate'], isNull);
      final session = task(cancelled)['session'];
      final journal = File(
        '${directory.path}/run/workers/$session/events.jsonl',
      );
      final lines = journal.readAsLinesSync();
      final last = lines.lastIndexWhere(
        (line) => (jsonDecode(line) as Json)['type'] == prefix,
      );
      expect(last, greaterThanOrEqualTo(0));
      journal.writeAsStringSync('${lines.take(last + 1).join('\n')}\n');

      if (expire) {
        final deadline = DateTime.parse(cancelled['deadline'] as String);
        await Future<void>.delayed(
          deadline.difference(DateTime.now()) +
              const Duration(milliseconds: 30),
        );
        final before = journal.readAsStringSync();
        final expired = await store().resume('run');
        expect(expired['stopReason'], 'deadline');
        expect(expired['aggregate'], isNull);
        expect(task(expired)['outputs'], isNull);
        expect(journal.readAsStringSync(), before);
        expect(calls, 3);
        return;
      }
      final result = await store().resume('run');
      expect(value(result), 'final');
      expect(task(result)['attempt'], 1);
      expect(result['budget'], {'limit': 5, 'charged': 5, 'reserved': 0});
      final after = journal.readAsStringSync();
      final events = journal.readAsLinesSync().map(
        (line) => jsonDecode(line) as Json,
      );
      expect(events.where((row) => row['type'] == 'runStarted'), hasLength(1));
      expect(
        events.where((row) => row['type'] == 'strategyReceipt'),
        hasLength(3),
      );
      expect(
        events.where((row) => row['type'] == 'modelResponded'),
        hasLength(prefix == 'strategyStopped' ? 0 : 1),
      );
      expect(events.where((row) => row['type'] == 'runFinished'), hasLength(1));
      expect(value(await store().status('run')), 'final');
      expect(value(await store().resume('run')), 'final');
      expect(journal.readAsStringSync(), after);
      expect(calls, 3);
    });
  }

  test(
    'supervisor assigns a named member and approves the current delivery',
    () async {
      final calls = <String>[];
      final graph = store((request) async {
        calls.add('${request.phase}:${request.actor}');
        return switch (request.phase) {
          'assign' => _answer('assign', {
            'member': 'b',
            'instructions': 'Check data',
          }),
          'work' => _answer('submit', {
            'outputs': {'result': 'report'},
          }),
          'review' => _answer('finalize', {
            'version': request.data['version'],
            'outputs': {'result': 'supervisor final'},
          }),
          _ => throw StateError('Unexpected phase'),
        };
      });
      final result = await graph.runPlan(
        'run',
        _manifest('supervisor', _supervisor, true)
          ..['tasks'][1]['strategy'] = {'mode': 'workflow'},
      );
      expect(value(result), 'supervisor final');
      expect(calls, ['assign:lead', 'work:b', 'review:lead']);
      expect(value(await graph.resume('run')), 'supervisor final');
      final session = task(result)['session'];
      for (final (file, field) in [
        (File('${directory.path}/run/events.jsonl'), 'strategyReceiptVersion'),
        (
          File('${directory.path}/run/workers/$session/events.jsonl'),
          'receiptDigest',
        ),
      ]) {
        final old = file
            .readAsLinesSync()
            .map((line) {
              final row = jsonDecode(line) as Json;
              row.remove(field);
              return jsonEncode(row);
            })
            .join('\n');
        file.writeAsStringSync('$old\n');
      }
      expect(value(await store().status('run')), 'supervisor final');
      expect(calls.length, 3);
    },
  );

  test(
    'finalization requires supervisor authority, current version, and declared ports',
    () async {
      for (final (id, mode, version, port) in [
        ('team', 'team', 1, 'result'),
        ('old', 'supervisor', 0, 'result'),
        ('port', 'supervisor', 1, 'extra'),
      ]) {
        final graph = store(
          (request) async => switch (request.phase) {
            'assign' => _answer('assign', {
              'member': 'b',
              'instructions': 'Draft',
            }),
            'discover' => _answer('claim'),
            'work' => _answer('submit', {
              'outputs': {'result': 'draft'},
            }),
            _ => _answer('finalize', {
              'version': version,
              'outputs': {port: 'final'},
            }),
          },
        );
        final result = await graph.runPlan(
          id,
          _manifest(mode, mode == 'team' ? _team : _supervisor),
        );
        expect(task(result)['status'], 'invalidDecision');
        expect(result['aggregate'], isNull);
      }
    },
  );

  test(
    'rejects an all-workflow supervisor and a member beyond the swarm limit',
    () async {
      final graph = store();
      await expectLater(
        graph.runPlan('labels', _manifest('supervisor', {'mode': 'workflow'})),
        throwsFormatException,
      );
      final far = {
        ..._swarm,
        'members': ['a', 'b', 'c'],
        'handoffs': {
          'a': ['b'],
          'b': ['c'],
        },
      };
      await expectLater(
        graph.runPlan('too-far', _manifest('swarm', far)),
        throwsFormatException,
      );
    },
  );

  test(
    'team discovers, claims and reviews; workflow uses only the approved revision',
    () async {
      final calls = <String>[];
      final graph = store((request) async {
        calls.add('${request.phase}:${request.actor}');
        final version = request.data['version'];
        switch (request.phase) {
          case 'discover':
            return _answer(request.actor == 'a' ? 'pass' : 'claim');
          case 'work':
            if (version == 2) expect(request.data['reviewFeedback'], 'Revise');
            return _answer('submit', {
              'outputs': {'result': 'version-$version'},
            });
          case 'review':
            expect(request.data['proposal'], {'result': 'version-$version'});
            return version == 1
                ? _answer('return', {'feedback': 'Revise'})
                : _answer('approve');
          default:
            throw StateError('Unexpected phase');
        }
      });
      final result = await graph.runPlan(
        'run',
        _manifest('workflow', _team, true),
      );
      expect(value(result), 'version-2');
      expect(calls, [
        'discover:a',
        'discover:b',
        'work:b',
        'review:review',
        'work:b',
        'review:review',
      ]);
      expect(value(await graph.resume('run')), 'version-2');
      expect(calls.length, 6);
    },
  );

  test(
    'workflow releases dependent work and preserves the approved edge',
    () async {
      final graph = store();
      final result = await graph.runPlan(
        'run',
        _manifest('workflow', null, true),
      );
      expect(value(result), 'workflow');
      expect(
        result['tasks']['joined']['approvedInputs']['approved']['task'],
        'item',
      );
    },
  );

  test('swarm can hand off only along admitted edges', () async {
    final calls = <String>[];
    final graph = store((request) async {
      calls.add(request.actor);
      if (request.actor == 'a') {
        return _answer('handoff', {'peer': 'b', 'message': 'Take over'});
      }
      expect(request.data['handoffMessage'], 'Take over');
      expect(request.data['eligiblePeers'], isEmpty);
      return _answer('finish', {
        'outputs': {'result': 'done'},
      });
    });
    final manifest = _manifest('swarm', _swarm);
    expect(value(await graph.runPlan('run', manifest)), 'done');
    expect(calls, ['a', 'b']);

    final denied = store(
      (_) async =>
          _answer('handoff', {'peer': 'lead', 'message': 'Outside authority'}),
    );
    expect(
      task(await denied.runPlan('denied', manifest))['status'],
      'invalidDecision',
    );

    final cycle = _manifest('swarm', {
      ..._swarm,
      'handoffs': {
        'a': ['b'],
        'b': ['a'],
      },
    });
    await expectLater(denied.runPlan('cycle', cycle), throwsFormatException);
    expect(Directory('${directory.path}/cycle').existsSync(), isFalse);
  });

  test(
    'revocation cancels live work and prevents late output from publishing',
    () async {
      final start = Completer<void>();
      final changes = StreamController<void>.broadcast(sync: true);
      addTearDown(changes.close);
      var allowed = true;
      final graph = store(
        null,
        StrategyAuthority(
          _revisions,
          (request) async {
            if (request.phase == 'discover') return _answer('claim');
            start.complete();
            await request.cancellation.signal;
            return _answer('submit', {
              'outputs': {'result': 'late'},
            });
          },
          currentRevisions: () => {..._revisions, if (!allowed) 'a': 'revoked'},
          changes: changes.stream,
        ),
      );
      final running = graph.runPlan('run', _manifest('team', _team));
      await start.future;
      allowed = false;
      changes.add(null);
      final stopped = await running;
      expect(task(stopped)['status'], 'revoked');
      expect(task(await graph.status('run'))['status'], 'revoked');
      expect(stopped['aggregate'], isNull);
    },
  );

  test(
    'cancellation and a new store reuse an existing claim and submission',
    () async {
      final signal = Cancellation();
      final graph = store((request) async {
        if (request.phase == 'discover') return _answer('claim');
        if (request.phase == 'work') {
          return _answer('submit', {
            'outputs': {'result': 'keep'},
          });
        }
        signal.cancel();
        return _answer('approve');
      });
      final stopped = await graph.runPlan(
        'run',
        _manifest('team', _team),
        cancellation: signal,
      );
      expect(task(stopped)['status'], 'cancelled');
      final calls = <String>[];
      final reopened = store((request) async {
        calls.add(request.phase);
        expect(request.data['proposal'], {'result': 'keep'});
        return _answer('approve');
      });
      expect(value(await reopened.resume('run')), 'keep');
      expect(calls, ['review']);
    },
  );

  test(
    'hosted storage retains cancellation and approval receipts across opens',
    () async {
      final storage = ExampleStore();
      final signal = Cancellation()..cancel();
      final phases = <String>[];
      GraphStore reopen() => GraphStore.stored(
        storage,
        _policy,
        {},
        strategyAuthority: StrategyAuthority(_revisions, (request) async {
          phases.add(request.phase);
          return switch (request.phase) {
            'discover' => _answer('claim'),
            'work' => _answer('submit', {
              'outputs': {'result': 'hosted'},
            }),
            'review' => _answer('approve'),
            _ => throw StateError('Unexpected phase'),
          };
        }),
      );
      final paused = await reopen().runPlan(
        'hosted',
        _manifest('team', _team),
        cancellation: signal,
      );
      expect(paused['stopReason'], 'cancelled');
      expect((await reopen().status('hosted'))['stopReason'], 'cancelled');
      expect(phases, isEmpty);
      final result = await reopen().resume('hosted');
      expect(value(result), 'hosted');
      expect(result['stopReason'], isNull);
      expect(value(await reopen().resume('hosted')), 'hosted');
      expect(phases, ['discover', 'work', 'review']);
    },
  );

  test('shared budget caps retries and deadline survives reopening', () async {
    final stopped = store((_) async => _answer('invalid'));
    final manifest = _manifest('supervisor', _supervisor)..['budget'] = 5;
    expect(
      task(await stopped.runPlan('run', manifest))['status'],
      'invalidDecision',
    );
    expect(task(await stopped.resume('run'))['status'], 'budget');

    final graph = store((request) async {
      await request.cancellation.signal;
      return _answer('claim');
    });
    final short = _manifest('team', _team)..['deadlineMs'] = 60;
    final expired = await graph.runPlan('expired', short);
    expect(expired['stopReason'], 'deadline');
    final reopened = await graph.resume('expired');
    expect(reopened['stopReason'], 'deadline');
    expect(reopened['deadline'], expired['deadline']);
    expect(reopened['aggregate'], isNull);
  });
}
