import 'dart:convert';

import 'package:flutter_agent_harness/mcp_evidence.dart';
import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/context.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:test/test.dart';

void main() {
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
        final result = {'status': 'ok', 'text': 'a' * 300};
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
      expect(commit['toSequence'], 2);
      expect(
        view.where((m) => m['role'] == 'tool').map((m) => m['toolCallId']),
        ['id1', 'id2'],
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
