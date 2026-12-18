import 'dart:async';
import 'dart:io';

import 'package:harness_cli/src/app/host.dart';
import 'package:test/test.dart';

import 'support/cli_terminal.dart';

void main() {
  test(
    'successive commands receive one interrupt and ignore idle signals',
    () async {
      final terminal = TestTerminal([]);
      final received = <String>[];
      final first = terminal.interruptEvents.listen(
        (_) => received.add('first'),
      );
      terminal.signals.add(null);
      await Future<void>.delayed(Duration.zero);
      await first.cancel();

      terminal.signals.add(null);
      await Future<void>.delayed(Duration.zero);
      final second = terminal.interruptEvents.listen(
        (_) => received.add('second'),
      );
      await Future<void>.delayed(Duration.zero);
      expect(received, ['first']);

      terminal.signals.add(null);
      await Future<void>.delayed(Duration.zero);
      expect(received, ['first', 'second']);
      await second.cancel();
      await terminal.signals.close();
    },
  );

  test(
    'IO terminal detaches its signal source when the command exits',
    () async {
      final terminal = _SignalTerminal();
      final first = terminal.interruptEvents.listen((_) {});
      final second = terminal.interruptEvents.listen((_) {});
      expect(terminal.activeListeners, 2);
      await first.cancel();
      expect(terminal.activeListeners, 1);
      await second.cancel();
      expect(terminal.activeListeners, 0);
    },
  );
}

final class _SignalTerminal extends IoTerminal {
  int activeListeners = 0;

  @override
  Stream<ProcessSignal> get signals => StreamController<ProcessSignal>(
    onListen: () => activeListeners++,
    onCancel: () => activeListeners--,
  ).stream;
}
