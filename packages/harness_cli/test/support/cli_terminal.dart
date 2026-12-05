import 'dart:async';
import 'package:harness_cli/src/app/host.dart';

class TestTerminal implements Terminal {
  final input = StreamController<String>(), signals = StreamController<void>();
  final writes = <String>[], errors = <String>[];
  final List<(String, String)> steps;
  TestTerminal(this.steps);
  @override
  Stream<String> get lines => input.stream;
  @override
  Stream<void> get interrupts => signals.stream;
  @override
  bool get supportsAnsi => false;
  @override
  bool get outputIsTerminal => false;
  @override
  bool get inputIsTerminal => true;
  @override
  void writeError(String s) => errors.add(s);
  @override
  void write(String s) {
    writes.add(s);
    if (steps.isEmpty || !s.contains(steps.first.$1)) return;
    final reply = steps.removeAt(0).$2;
    if (reply == '<EOF>') {
      input.close();
    } else if (reply == '<interrupt>') {
      signals.add(null);
    } else {
      for (final l in reply.split('\n')) input.add(l);
    }
  }
}
