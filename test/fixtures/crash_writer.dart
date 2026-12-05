import 'dart:io';
import 'package:flutter_agent_harness/durable.dart';
import 'package:flutter_agent_harness/runtime.dart';

Future<void> main(List<String> args) async {
  final session = DurableSession(Directory('${args[0]}/${args[1]}'));
  await session.submit(
    'crash',
    'Create receipt',
    (h, t) async => h.last['role'] == 'user'
        ? Reply.call('write_file', {'path': 'receipt', 'content': 'paid'})
        : Reply.answer('Done'),
    (e) async => true,
    onEvent: (event) {
      if (event['type'] == args[2]) {
        if (Platform.isWindows) exit(99);
        if (!Process.killPid(pid, ProcessSignal.sigkill)) {
          exit(1);
        }
        // Signal delivery can lag. Keep this event as the last journal entry.
        while (true) {
          sleep(const Duration(seconds: 1));
        }
      }
    },
  );
}
