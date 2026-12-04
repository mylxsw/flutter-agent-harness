import 'dart:async';
import 'dart:io';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/workspace.dart';
import 'package:test/test.dart';

void main() {
  for (final action in [
    'approve',
    'deny',
    'cancel',
    'pending',
    'conflict',
    'create',
    'appeared',
    'readonly',
  ]) {
    test('file proposal: $action', () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final file = File('${root.path}/note');
      final create = ['create', 'appeared'].contains(action);
      if (!create) file.writeAsStringSync('old');
      final tools = Workspace(root).tools(writable: action != 'readonly');
      final args = {
        'path': 'note',
        'content': 'new',
        if (!create)
          'expectedVersion': tools['read_file']!.execute({
            'path': 'note',
          })['version'],
      };
      final token = Cancellation();
      final log = MemoryLog();
      final status = await Run(
        log: log,
        tools: tools,
        cancellation: token,
        approve: (event) async {
          expect(action, isNot('readonly'));
          expect(event['diff'], contains('+new'));
          if (['conflict', 'appeared'].contains(action))
            file.writeAsStringSync('external');
          if (action == 'cancel' || action == 'pending') token.cancel();
          if (action == 'pending') return Completer<bool>().future;
          return action != 'deny';
        },
        model: (history, _) async => history.length == 1
            ? Reply.call(create ? 'write_file' : 'edit_file', args)
            : Reply.answer('Done'),
      ).execute('Change');
      expect(file.readAsStringSync(), switch (action) {
        'create' || 'approve' => 'new',
        'conflict' || 'appeared' => 'external',
        _ => 'old',
      });
      final result = log.events.firstWhere(
        (e) => e['type'] == 'toolFinished',
      )['result'];
      expect(result['status'], switch (action) {
        'approve' || 'create' => 'ok',
        'deny' => 'denied',
        'cancel' || 'pending' => 'cancelled',
        'readonly' => 'unavailable',
        _ => 'conflict',
      });
      expect(
        status,
        ['pending', 'cancel'].contains(action) ? 'cancelled' : 'completed',
      );
    });
  }
}
