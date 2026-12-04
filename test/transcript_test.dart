import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/transcript.dart';
import 'package:test/test.dart';

void main() {
  const run = {
    'type': 'runStarted',
    'runId': 'r',
    'message': 'Inspect both',
    'requestId': 'a',
  };
  const call = {
    'runId': 'r',
    'name': 'edit_file',
    'arguments': {'path': 'a'},
    'toolCallId': 'c',
    'providerId': 'p',
  };
  for (final (type, approved, name, status) in [
    ('toolProposed', false, 'edit_file', 'notStarted'),
    ('approvalRequested', false, 'edit_file', 'interrupted'),
    ('approvalDecided', true, 'edit_file', 'interrupted'),
    ('approvalDecided', false, 'edit_file', 'denied'),
    ('toolStarted', false, 'read_file', 'interrupted'),
    ('toolFinished', false, 'edit_file', 'ok'),
  ]) {
    test('fold $name $type $approved into matching call and result', () {
      final events = <Json>[
        run,
        {
          'type': type,
          ...call,
          'name': name,
          'approved': approved,
          'result': {'status': status},
        },
      ];
      final recovery = Transcript.fold(events).recoveryRecords().toList();
      expect(recovery.last['status'], 'interrupted');
      final h = Transcript.fold([...events, ...recovery]).modelHistory();
      expect(h.last['result'], {'status': status});
      expect(h[1]['calls'].single['providerId'], h.last['providerId']);
    });
  }
  test(
    'two tool results from one model reply stay grouped after reopening',
    () {
      final events = <Json>[
        run,
        {'type': 'modelResponded', 'kind': 'call', 'runId': 'r'},
        for (final id in ['a', 'b']) ...[
          {...call, 'toolCallId': id, 'providerId': id, 'type': 'toolProposed'},
          {
            ...call,
            'toolCallId': id,
            'providerId': id,
            'type': 'toolFinished',
            'result': {'status': 'ok'},
          },
        ],
      ];
      final h = Transcript.fold(events).modelHistory();
      expect(h.map((m) => m['role']), ['user', 'assistant', 'tool', 'tool']);
      expect(h[1]['calls'].map((c) => c['providerId']), ['a', 'b']);
    },
  );
}
