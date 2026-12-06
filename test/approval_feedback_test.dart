import 'package:flutter_agent_harness/runtime.dart';
import 'package:test/test.dart';

void main() {
  for (final feedback in ['Keep the API.', '   ']) {
    test(
      'a denial sends its result before any sibling can prompt ($feedback)',
      () async {
        final log = MemoryLog();
        final proposals = <Json>[];
        final writes = <String>[];
        final run = Run(
          log: log,
          model: (history, _) async {
            if (history.last['role'] == 'user') {
              return Reply.calls([
                RequestedTool('write_file', {'path': 'first.txt'}),
                RequestedTool('write_file', {'path': 'second.txt'}),
              ]);
            }
            final results = [
              for (final row in history)
                if (row['role'] == 'tool') row['result'],
            ];
            expect(results, [
              {
                'status': 'denied',
                if (feedback.trim().isEmpty)
                  'reason': 'userDeniedWithoutReason'
                else
                  'feedback': feedback,
              },
              {'status': 'skipped', 'reason': 'approvalDenied'},
            ]);
            return Reply.answer('Revising');
          },
          tools: {
            'write_file': Tool((args) {
              writes.add(args['path'] as String);
              return {'status': 'ok'};
            }, diff: (_) => '+new content'),
          },
          decideWithReason: (proposal) async {
            proposals.add(proposal);
            return ApprovalDecision('deny', reason: feedback);
          },
        );
        expect(await run.execute('Propose two edits'), 'completed');
        expect(proposals.single['remainingEditPaths'], ['second.txt']);
        expect(writes, isEmpty);
      },
    );
  }
}
