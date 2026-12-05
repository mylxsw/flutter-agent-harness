import 'package:test/test.dart';
import 'package:flutter_agent_harness/transcript.dart';

void main() {
  test(
    'interrupted commands and unfinished background jobs block the next turn',
    () {
      final rows = [
        {
          'type': 'toolStarted',
          'toolCallId': 'c',
          'name': 'run_command',
          'sideEffect': 'exec',
        },
      ];
      expect(Transcript.fold(rows).unresolved.single['toolCallId'], 'c');
      final background = [
        ...rows,
        {'type': 'jobSpawned', 'jobId': 'job', 'toolCallId': 'c'},
        {
          'type': 'toolFinished',
          'name': 'run_command',
          'toolCallId': 'c',
          'result': {'status': 'running', 'jobId': 'job'},
        },
      ];
      expect(Transcript.fold(background).unresolved.single['toolCallId'], 'c');
      expect(
        Transcript.fold([
          ...background,
          {'type': 'jobFinished', 'jobId': 'job'},
        ]).unresolved,
        isEmpty,
      );
    },
  );
}
