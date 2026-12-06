import 'dart:io';
import 'package:harness_cli/harness_cli.dart';
import 'package:test/test.dart';
import '../support/cli_terminal.dart';

class _Console extends TestTerminal {
  _Console(super.steps);
  @override
  bool get outputIsTerminal => true;
}

void main() {
  test(
    'startup failure leaves the input stream available to plain mode',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/work')..createSync();
      final console = _Console([('you> ', 'hello'), ('you> ', '/exit')]);
      final host = HarnessHost(console, Platform.operatingSystem, {}, work);
      final result =
          await Harness(
            host,
            tuiRunner: (_) async => throw TuiUnavailable(),
          ).run([
            '--model',
            'scripted:test',
            '--config',
            '${root.path}/config',
            '--store',
            '${root.path}/store',
          ]);
      expect(result, 0);
      expect(console.errors.single, contains('using plain mode'));
      expect(console.writes.join(), contains('You said: hello'));
    },
  );
}
