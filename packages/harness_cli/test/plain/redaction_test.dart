import 'dart:convert';
import 'dart:io';
import 'package:harness_cli/src/app/providers.dart';
import 'package:harness_cli/harness_cli.dart';
import 'package:test/test.dart';
import '../support/cli_terminal.dart';

void main() {
  void configure(File file, String variable) {
    file.writeAsStringSync(
      jsonEncode({
        'schemaVersion': 2,
        'connections': {
          'fixture': {
            'protocol': providers.keys.first,
            'baseUrl': 'http://localhost:1',
            'apiKeyEnv': variable,
          },
        },
      }),
    );
  }

  test(
    'workspace credentials never reach the initial session record',
    () async {
      const key = 'sentinel-key-12345678';
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/$key')..createSync();
      configure(File('${root.path}/config'), 'MY_API_KEY');
      final terminal = TestTerminal([('you> ', 'hello'), ('you> ', '/exit')]);
      await Harness(
        HarnessHost(terminal, Platform.operatingSystem, {
          'MY_API_KEY': key,
        }, work),
      ).run([
        '--model',
        'scripted:test',
        '--config',
        '${root.path}/config',
        '--store',
        '${root.path}/store',
      ]);
      final store = Directory('${root.path}/store');
      if (store.existsSync()) {
        for (final f in store.listSync(recursive: true).whereType<File>()) {
          expect(f.readAsStringSync(), isNot(contains(key)), reason: f.path);
        }
      }
      expect(
        [...terminal.errors, ...terminal.writes].join(),
        isNot(contains(key)),
      );
    },
  );
  test('paths and setup never expose a configured short credential', () async {
    final root = Directory.systemTemp.createTempSync();
    addTearDown(() => root.deleteSync(recursive: true));
    const secret = 'p4ss_7';
    final terminal = TestTerminal([]);
    final app = Harness(
      HarnessHost(terminal, Platform.operatingSystem, {
        'CUSTOM_GATEWAY': secret,
        'MY_API_KEY': secret,
      }, root),
    );
    final file = File('${root.path}/config-$secret');
    final flags = ['--config', file.path, '--store', '${root.path}/store'];
    configure(file, 'CUSTOM_GATEWAY');
    expect(await app.run([...flags, 'config', 'path']), 0);
    expect(terminal.writes.join(), isNot(contains(secret)));
    expect(
      await app.run([
        ...flags,
        'init',
        '--non-interactive',
        '--provider',
        providers.keys.first,
        '--api-key-env',
        'CUSTOM_GATEWAY',
        '--model',
        secret,
      ]),
      1,
    );
    expect(file.readAsStringSync(), isNot(contains(secret)));
  });
  test('credentials in tool results never reach the session journal', () async {
    const key = 'sentinel-key-12345678';
    final root = Directory.systemTemp.createTempSync();
    addTearDown(() => root.deleteSync(recursive: true));
    final work = Directory('${root.path}/work')..createSync();
    configure(File('${root.path}/config'), 'SAMPLE_API_KEY');
    File('${work.path}/note')..writeAsStringSync(key);
    File('${work.path}/emit.dart').writeAsStringSync("""import 'dart:convert';
import 'dart:io';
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
          '--permission-mode',
          'bypassPermissions',
          '--model',
          'scripted:test',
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
