import 'dart:convert';

import 'package:flutter_agent_harness/mcp_evidence.dart';
import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/context.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:test/test.dart';

void main() {
  test(
    'automatic compaction starts at the configured ratio and repeats',
    () async {
      final events = <Json>[
        {'type': 'runStarted', 'sequence': 1, 'message': 'first fact ' * 800},
        {
          'type': 'modelResponded',
          'sequence': 2,
          'kind': 'answer',
          'text': 'done',
        },
        {'type': 'runStarted', 'sequence': 3, 'message': 'second fact ' * 800},
        {
          'type': 'modelResponded',
          'sequence': 4,
          'kind': 'answer',
          'text': 'done',
        },
        {'type': 'runStarted', 'sequence': 5, 'message': 'active instruction'},
      ];
      final history = <Json>[
        {'role': 'user', 'text': 'first fact ' * 800},
        {'role': 'assistant', 'text': 'done'},
        {'role': 'user', 'text': 'second fact ' * 800},
        {'role': 'assistant', 'text': 'done'},
        {'role': 'user', 'text': 'active instruction'},
      ];
      final planner = ContextPlanner(
        6000,
        512,
        () => events,
        (type, data) => events.add({'type': type, ...data}),
        null,
      );
      expect(planner.automaticThreshold, 4800);
      final first = await planner.prepare(history, {}, Cancellation());
      final firstCommit = events.lastWhere(
        (event) => event['type'] == 'compactionCommitted',
      );
      expect(planner.calibratedSize(first, {}), lessThan(4800));

      events.addAll([
        {'type': 'runStarted', 'sequence': 6, 'message': 'third fact ' * 2000},
        {
          'type': 'modelResponded',
          'sequence': 7,
          'kind': 'answer',
          'text': 'done',
        },
        {
          'type': 'runStarted',
          'sequence': 8,
          'message': 'new active instruction',
        },
      ]);
      final secondHistory = [
        ...history,
        {'role': 'user', 'text': 'third fact ' * 2000},
        {'role': 'assistant', 'text': 'done'},
        {'role': 'user', 'text': 'new active instruction'},
      ];
      final second = await planner.prepare(secondHistory, {}, Cancellation());
      final commits = events.where(
        (event) => event['type'] == 'compactionCommitted',
      );
      expect(commits, hasLength(2));
      expect(
        commits.last['toSequence'],
        greaterThan(firstCommit['toSequence']),
      );
      expect(second.where((m) => m['role'] == 'user'), hasLength(3));
      expect(second.last['text'], 'new active instruction');
    },
  );

  test(
    'malformed summaries retain pure conversation evidence in fallback',
    () async {
      final fact = '重要事实。' * 500;
      final events = <Json>[
        {'type': 'runStarted', 'sequence': 1, 'message': fact},
        {
          'type': 'modelResponded',
          'sequence': 2,
          'kind': 'answer',
          'text': 'ack',
        },
        {'type': 'runStarted', 'sequence': 3, 'message': 'older detail ' * 500},
        {
          'type': 'modelResponded',
          'sequence': 4,
          'kind': 'answer',
          'text': 'ack',
        },
        {
          'type': 'runStarted',
          'sequence': 5,
          'message': 'keep this newer fact',
        },
      ];
      final history = <Json>[
        {'role': 'user', 'text': fact},
        {'role': 'assistant', 'text': 'ack'},
        {'role': 'user', 'text': 'older detail ' * 500},
        {'role': 'assistant', 'text': 'ack'},
        {'role': 'user', 'text': 'keep this newer fact'},
      ];
      final planner = ContextPlanner(
        6000,
        512,
        () => events,
        (type, data) => events.add({'type': type, ...data}),
        const _MalformedSummary(),
      );
      final view = await planner.prepare(
        history,
        {},
        Cancellation(),
        force: true,
      );
      final commit = events.singleWhere(
        (event) => event['type'] == 'compactionCommitted',
      );
      expect(commit['method'], 'mechanical');
      expect(commit['summary']['notes'], contains('older detail'));
      expect(view.last['text'], 'keep this newer fact');
    },
  );

  test('automatic compaction triggers at the exact ratio boundary', () async {
    final old = 'old fact ' * 900;
    final events = <Json>[
      {'type': 'runStarted', 'sequence': 1, 'message': old},
      {
        'type': 'modelResponded',
        'sequence': 2,
        'kind': 'answer',
        'text': 'done',
      },
      {'type': 'runStarted', 'sequence': 3, 'message': 'active instruction'},
    ];
    final history = <Json>[
      {'role': 'user', 'text': old},
      {'role': 'assistant', 'text': 'done'},
      {'role': 'user', 'text': 'active instruction'},
    ];
    final probe = ContextPlanner(10000, 0, () => events, (_, _) {}, null);
    final exact = probe.calibratedSize(history, {});
    var window = (exact * 5 / 4).ceil();
    while (ContextPlanner(
          window,
          0,
          () => events,
          (_, _) {},
          null,
        ).automaticThreshold !=
        exact) {
      window++;
    }
    final planner = ContextPlanner(
      window,
      0,
      () => events,
      (type, data) => events.add({'type': type, ...data}),
      const _ShortSummary(),
    );
    expect(planner.automaticThreshold, exact);
    await planner.prepare(history, {}, Cancellation());
    expect(
      events.where((event) => event['type'] == 'compactionCommitted'),
      isNotEmpty,
    );
  });

  test(
    'clips only the historical pin and keeps the latest image turn with its tool group',
    () async {
      final old = 'historical instruction ' * 1000;
      final current = 'current steer ' * 300;
      final call = {
        'toolCallId': 'current-call',
        'name': 'read_file',
        'arguments': {'path': 'note.txt'},
      };
      final events = <Json>[
        {'type': 'runStarted', 'sequence': 1, 'message': old},
        {
          'type': 'modelResponded',
          'sequence': 2,
          'kind': 'answer',
          'text': 'done',
        },
        {'type': 'runStarted', 'sequence': 3, 'message': current},
        {
          'type': 'toolFinished',
          'sequence': 4,
          ...call,
          'result': {'status': 'ok', 'text': 'x' * 9000},
        },
      ];
      final history = <Json>[
        {'role': 'user', 'text': old},
        {'role': 'assistant', 'text': 'done'},
        {
          'role': 'user',
          'text': current,
          'images': [
            {'mediaType': 'image/png', 'data': 'image-bytes'},
          ],
        },
        {
          'role': 'assistant',
          'calls': [call],
        },
        {
          'role': 'tool',
          ...call,
          'result': {'status': 'ok', 'text': 'x' * 9000},
        },
      ];
      final planner = ContextPlanner(
        6000,
        512,
        () => events,
        (type, data) => events.add({'type': type, ...data}),
        null,
      );
      final view = await planner.prepare(
        history,
        {},
        Cancellation(),
        force: true,
      );
      final users = view.where((m) => m['role'] == 'user').toList();
      expect(
        users.any((m) => m['text'].contains('use history_search')),
        isTrue,
      );
      final latest = users.singleWhere((m) => m['text'] == current);
      expect(latest['images'], isNotEmpty);
      expect(
        view.any(
          (m) =>
              m['role'] == 'assistant' &&
              (m['calls'] as List).single['toolCallId'] == 'current-call',
        ),
        isTrue,
      );
      final commit = events.singleWhere(
        (event) => event['type'] == 'compactionCommitted',
      );
      expect(commit['summary']['goal'].length, lessThanOrEqualTo(2400));
    },
  );

  test('a multi-call tool group is kept as complete pairs', () async {
    final events = <Json>[
      {'type': 'runStarted', 'sequence': 1, 'message': 'start'},
    ];
    final history = <Json>[
      {'role': 'user', 'text': 'start'},
    ];
    for (final (base, size) in [(2, 200), (4, 300)]) {
      final calls = [
        for (var i = 0; i < 2; i++)
          {
            'toolCallId': 'call${base + i}',
            'name': 'read_file',
            'arguments': {'path': 'file${base + i}'},
          },
      ];
      for (final (i, call) in calls.indexed) {
        events.add({
          'type': 'toolFinished',
          'sequence': base + i,
          ...call,
          'result': {'status': 'ok', 'text': 'x' * size},
        });
      }
      history.add({'role': 'assistant', 'calls': calls});
      for (final call in calls) {
        history.add({
          'role': 'tool',
          ...call,
          'result': {'status': 'ok', 'text': 'x' * size},
        });
      }
    }
    final planner = ContextPlanner(
      2500,
      256,
      () => events,
      (type, data) => events.add({'type': type, ...data}),
      null,
    );
    final view = await planner.prepare(
      history,
      {},
      Cancellation(),
      force: true,
    );
    final ids = view
        .where((m) => m['role'] == 'tool')
        .map((m) => m['toolCallId'])
        .toList();
    for (final id in ids) {
      expect(
        view.any(
          (m) =>
              m['role'] == 'assistant' &&
              (m['calls'] as List).any((call) => call['toolCallId'] == id),
        ),
        isTrue,
      );
    }
  });

  test(
    'skips keep the compaction recovery chain and handle no actionable prefix',
    () async {
      final events = <Json>[
        {'type': 'runStarted', 'sequence': 1, 'message': 'start'},
        {
          'type': 'modelResponded',
          'sequence': 2,
          'kind': 'answer',
          'text': 'done',
        },
        {'type': 'runStarted', 'sequence': 3, 'message': 'active'},
      ];
      final planner = ContextPlanner(
        3000,
        256,
        () => events,
        (type, data) => events.add({'type': type, ...data}),
        const _NonShrinkingSummary(),
      );
      await planner.prepare(
        [
          {'role': 'user', 'text': 'start'},
          {'role': 'assistant', 'text': 'done'},
          {'role': 'user', 'text': 'active'},
        ],
        {},
        Cancellation(),
        force: true,
      );
      final started = events.singleWhere(
        (e) => e['type'] == 'compactionStarted',
      );
      final skipped = events.singleWhere(
        (e) => e['type'] == 'compactionSkipped',
      );
      expect(skipped['compactionId'], started['compactionId']);
      await ContextPlanner(3000, 256, () => events, (_, _) {}, null).prepare(
        [
          {'role': 'user', 'text': 'start'},
          {'role': 'assistant', 'text': 'done'},
          {'role': 'user', 'text': 'active'},
        ],
        {},
        Cancellation(),
      );

      final onlyTurnEvents = <Json>[
        {'type': 'runStarted', 'sequence': 1, 'message': 'only turn'},
      ];
      await ContextPlanner(
        3000,
        256,
        () => onlyTurnEvents,
        (type, data) => onlyTurnEvents.add({'type': type, ...data}),
        null,
      ).prepare(
        [
          {'role': 'user', 'text': 'only turn'},
        ],
        {},
        Cancellation(),
        force: true,
      );
      expect(
        onlyTurnEvents.singleWhere(
          (e) => e['type'] == 'compactionSkipped',
        )['reason'],
        'noActionablePrefix',
      );
    },
  );

  test(
    'the protected tail keeps the newest complete exchange even when it exceeds its token share',
    () async {
      final events = <Json>[
        {
          'type': 'runStarted',
          'sequence': 1,
          'message': 'Keep the instruction',
        },
      ];
      final history = <Json>[
        {'role': 'user', 'text': 'Keep the instruction'},
      ];
      for (var i = 0; i < 8; i++) {
        final call = {
          'toolCallId': 'id$i',
          'name': 'read_file',
          'arguments': {'path': 'file$i'},
        };
        final result = {'status': 'ok', 'text': 'a' * (i == 7 ? 4500 : 300)};
        events.add({
          'type': 'toolFinished',
          'sequence': i + 2,
          ...call,
          'result': result,
        });
        history.addAll([
          {
            'role': 'assistant',
            'calls': [call],
          },
          {'role': 'tool', ...call, 'result': result},
        ]);
      }
      final planner = ContextPlanner(
        4500,
        512,
        () => events,
        (type, data) => events.add({'type': type, ...data}),
        null,
      );
      final view = await planner.prepare(
        history,
        {},
        Cancellation(),
        force: true,
      );
      final commit = events.singleWhere(
        (e) => e['type'] == 'compactionCommitted',
      );
      expect(commit['toSequence'], 8);
      expect(
        view.where((m) => m['role'] == 'tool').map((m) => m['toolCallId']),
        ['id7'],
      );
      expect(
        view
            .where((m) => m['role'] == 'assistant')
            .single['calls'][0]['toolCallId'],
        'id7',
      );
      expect(view.any((m) => m['text'] == 'Keep the instruction'), true);
    },
  );

  test(
    'a forced compaction cuts before the newest exchange instead of skipping',
    () async {
      final events = <Json>[
        {
          'type': 'runStarted',
          'sequence': 1,
          'message': 'Start',
        },
      ];
      final history = <Json>[
        {'role': 'user', 'text': 'Start'},
      ];
      for (var i = 0; i < 3; i++) {
        final call = {
          'toolCallId': 'id$i',
          'name': 'read_file',
          'arguments': {'path': 'file$i'},
        };
        final result = {'status': 'ok', 'text': 'a' * 3000};
        events.add({
          'type': 'toolFinished',
          'sequence': i + 2,
          ...call,
          'result': result,
        });
        history.addAll([
          {
            'role': 'assistant',
            'calls': [call],
          },
          {'role': 'tool', ...call, 'result': result},
        ]);
      }
      final planner = ContextPlanner(
        5000,
        512,
        () => events,
        (type, data) => events.add({'type': type, ...data}),
        null,
      );
      final view = await planner.prepare(
        history,
        {},
        Cancellation(),
        force: true,
      );
      final commit = events.singleWhere(
        (e) => e['type'] == 'compactionCommitted',
      );
      expect(commit['toSequence'], 3);
      expect(
        view.where((m) => m['role'] == 'tool').map((m) => m['toolCallId']),
        ['id2'],
      );
    },
  );

  test(
    'live MCP arguments do not enter the summary request or committed notes',
    () async {
      const opaque = 'opaque-synthetic-credential';
      const configured = 'configured-synthetic-credential';
      const numeric = 34791;
      final events = <Json>[
        {
          'type': 'runStarted',
          'sequence': 1,
          'message': 'Keep the instruction',
        },
      ];
      final history = <Json>[
        {'role': 'user', 'text': 'Keep the instruction'},
      ];
      for (var i = 0; i < 8; i++) {
        final call = {
          'toolCallId': 'id$i',
          'name': 'mcp_invoke',
          'arguments': {
            'arguments': {
              'headers': [
                {'name': 'X-API-Key', 'value': opaque},
              ],
              'reference': ['prefix $configured suffix', numeric],
            },
          },
        };
        final result = {'status': 'ok', 'text': 'a' * (i == 7 ? 4500 : 300)};
        events.add({
          'type': 'toolFinished',
          'name': 'mcp_invoke',
          'toolCallId': 'id$i',
          'sequence': i + 2,
          'result': result,
        });
        history.addAll([
          {
            'role': 'assistant',
            'calls': [call],
          },
          {'role': 'tool', ...call, 'result': result},
        ]);
      }
      final model = _UnsafeSummary(opaque, configured, numeric);
      final secrets = {configured, '0$numeric'};
      final planner = ContextPlanner(
        5000,
        512,
        () => events,
        (type, data) => events.add({'type': type, ...data}),
        model,
      );
      await planner.prepare(
        history,
        {},
        Cancellation(),
        force: true,
        protectEvidence: (document) =>
            protectMcpCompaction(document, secrets, found: secrets.add),
      );
      expect(model.request, contains('[redacted]'));
      expect(model.request, isNot(contains(opaque)));
      expect(model.request, isNot(contains(configured)));
      expect(model.request, isNot(contains(numeric.toString())));
      final commit = events.singleWhere(
        (e) => e['type'] == 'compactionCommitted',
      );
      expect(commit['method'], 'model');
      expect(commit['summary']['notes'], '[redacted] and [redacted]');
      expect(commit['summary']['progress'], [
        '[redacted]',
        {'note': '[redacted]'},
      ]);
      expect(jsonEncode(history), contains(numeric.toString()));
      expect(jsonEncode(history), contains(opaque));
    },
  );
}

class _MalformedSummary implements ModelClient {
  const _MalformedSummary();

  @override
  String get adapter => 'fixture';

  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    yield TextDelta('not json');
    yield AttemptCompleted('endTurn', 'answer');
  }
}

class _ShortSummary implements ModelClient {
  const _ShortSummary();

  @override
  String get adapter => 'fixture';

  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    yield TextDelta(
      jsonEncode({
        'goal': 'g',
        'notes': 'n',
        'progress': [],
        'decisions': [],
        'files': [],
        'openItems': [],
      }),
    );
    yield AttemptCompleted('endTurn', 'answer');
  }
}

class _NonShrinkingSummary implements ModelClient {
  const _NonShrinkingSummary();

  @override
  String get adapter => 'fixture';

  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    yield TextDelta(
      jsonEncode({
        'goal': 'Continue',
        'notes': 'x' * 15000,
        'progress': [],
        'decisions': [],
        'files': [],
        'openItems': [],
      }),
    );
    yield AttemptCompleted('endTurn', 'answer');
  }
}

class _UnsafeSummary implements ModelClient {
  final String opaque, configured;
  String? request;
  final int numeric;
  _UnsafeSummary(this.opaque, this.configured, this.numeric);
  @override
  String get adapter => 'fixture';
  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    request = history.single['text'] as String;
    yield TextDelta(
      jsonEncode({
        'goal': 'Continue',
        'notes': '$opaque and $configured',
        'progress': [
          numeric,
          {'note': numeric},
        ],
        'decisions': [],
        'files': [],
        'openItems': [],
      }),
    );
    yield AttemptCompleted('endTurn', 'answer');
  }
}
