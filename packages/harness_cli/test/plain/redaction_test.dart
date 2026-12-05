import 'dart:io';
import 'package:harness_cli/harness_cli.dart';
import 'package:test/test.dart';
import '../support/cli_terminal.dart';

void main() {
  test('credentials in tool results never reach the session journal', () async {
    const key = 'sentinel-key-12345678';
    final root = Directory.systemTemp.createTempSync();
    addTearDown(() => root.deleteSync(recursive: true));
    final work = Directory('${root.path}/work')..createSync();
    File('${work.path}/note')..writeAsStringSync(key);
    File('${work.path}/emit.dart').writeAsStringSync("""import 'dart:io';
Future<void> main() async {
  stdout.write('sentinel-');
  await stdout.flush();
  await Future<void>.delayed(const Duration(milliseconds:50));
  stdout.write('key-12345678');
}""");
    final terminal = TestTerminal([
      ('you> ', 'read note'),
      ('you> ', 'run dart emit.dart'),
      ('you> ', '/exit'),
    ]);
    final result =
        await Harness(
          HarnessHost(terminal, Platform.operatingSystem, {
            'SAMPLE_API_KEY': key,
          }, work),
        ).run([
          '--tier',
          'yolo',
          '--model',
          'scripted',
          '--config',
          '${root.path}/config',
          '--store',
          '${root.path}/store',
        ]);
    expect(result, 0);
    expect(
      Directory('${root.path}/store')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('stdout')),
      hasLength(1),
    );
    for (final f in Directory(
      '${root.path}/store',
    ).listSync(recursive: true).whereType<File>()) {
      expect(f.readAsStringSync().contains(key), isFalse, reason: f.path);
    }
  });
}
