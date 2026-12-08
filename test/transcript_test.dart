import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/transcript.dart';
import 'package:test/test.dart';

void main() {
  test('external outcomes settle only the wake IDs bound to that resume', () {
    final rows = <Json>[
      {
        'type': 'runResumed',
        'runId': 'parent',
        'requestId': 'first',
        'externalWakeIds': ['watch/1'],
      },
      {'type': 'runPaused', 'runId': 'parent', 'reason': 'awaitingTasks'},
      {
        'type': 'runResumed',
        'runId': 'parent',
        'requestId': 'second',
        'externalWakeIds': ['watch/2'],
      },
      {
        'type': 'externalResumeIntervention',
        'runId': 'parent',
        'requestId': 'first',
        'interventionRequired': true,
      },
      {'type': 'runFinished', 'runId': 'unrelated'},
    ];
    expect(Transcript.fold(rows).externalWakeOutcomes.settled, {'watch/1'});
    expect(Transcript.fold(rows).externalWakeOutcomes.pending, {'watch/2'});
    rows.add({
      'type': 'externalResumeIntervention',
      'runId': 'parent',
      'requestId': 'second',
      'interventionRequired': true,
    });
    expect(Transcript.fold(rows).externalWakeOutcomes.settled, {
      'watch/1',
      'watch/2',
    });
    expect(Transcript.fold(rows).externalWakeOutcomes.pending, isEmpty);
  });

  test('completed exit codes recognize a corrected workspace observation', () {
    Json result(
      String status, {
      String name = 'list_dir',
      String path = '.',
      String query = 'a',
      String reason = 'invalidCursor',
    }) => {
      'type': 'toolFinished',
      'name': name,
      'arguments': {'path': path, 'query': query},
      'result': status == 'success'
          ? {
              'entries': ['a'],
            }
          : {'status': status, if (status == 'rejected') 'reason': reason},
    };
    final bad = result('rejected', path: '');
    final ok = result('success');
    expect(completedToolExitCode([bad, ok]), 0);
    expect(completedToolExitCode([ok, bad]), 1);
    expect(
      completedToolExitCode([
        result('rejected', reason: 'outsideWorkspace'),
        ok,
      ]),
      1,
    );
    expect(
      completedToolExitCode([
        result('rejected', path: '', reason: 'outsideWorkspace'),
        ok,
      ]),
      0,
    );
    expect(completedToolExitCode([bad, result('success', path: 'other')]), 1);
    expect(
      completedToolExitCode([bad, result('success', name: 'read_file')]),
      1,
    );
    expect(
      completedToolExitCode([
        result('rejected', name: 'search_text'),
        result('ok', name: 'search_text', query: 'b'),
      ]),
      1,
    );
    for (final (status, code) in [
      ('denied', 2),
      ('conflict', 4),
      ('unavailable', 1),
    ]) {
      expect(completedToolExitCode([bad, result(status), ok]), code);
    }
    expect(
      completedToolExitCode([
        result('rejected', name: 'edit_file'),
        result('ok', name: 'edit_file'),
      ]),
      1,
    );
  });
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
  test('an unanswered approval recovers as a pause, not an interruption', () {
    final events = <Json>[
      run,
      {...call, 'type': 'toolProposed'},
      {
        ...call,
        'type': 'approvalRequested',
        'offers': ['once'],
      },
    ];
    final recovery = Transcript.fold(events).recoveryRecords().toList();
    expect(recovery.where((e) => e['type'] == 'toolFinished'), isEmpty);
    expect(recovery.where((e) => e['type'] == 'runFinished'), isEmpty);
    final pause = recovery.single;
    expect(pause['type'], 'runPaused');
    expect(pause['reason'], 'awaitingApproval');
    expect(pause['checkpoint']['next']['calls'], [
      {
        'toolCallId': 'c',
        'name': 'edit_file',
        'arguments': {'path': 'a'},
        'providerId': 'p',
      },
    ]);
    final after = Transcript.fold([...events, ...recovery]);
    expect(after.pause, isNotNull);
    expect(after.interrupted, isEmpty);
    expect(after.recoveryRecords(), isEmpty);
  });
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
