import 'package:harness_cli/src/app/controller.dart';
import 'package:test/test.dart';

void main() {
  test('completed steps count successful tool results without a status', () {
    Map<String, Object?> finished(String run, Object? result) => {
      'runId': run,
      'type': 'toolFinished',
      'result': result,
    };
    final events = [
      finished('t', {'path': 'README.md', 'content': ''}),
      finished('t', {'exitCode': 0, 'stdout': 'ok'}),
      finished('t', {'status': 'running', 'jobId': 'j'}),
      finished('t', {'exitCode': 1}),
      finished('t', {'status': 'denied'}),
      finished('t', {'status': 'cancelled', 'exitCode': 130}),
      finished('other', {'path': 'a'}),
      {'runId': 't', 'type': 'toolStarted'},
    ];
    expect(completedSteps(events, 't'), 3);
  });
}
