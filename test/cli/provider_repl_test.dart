import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/cli/harness_cli.dart';
import 'package:flutter_agent_harness/cli/providers.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:test/test.dart';
import '../support/cli_terminal.dart';

void main() {
  test(
    'an authentication error echoing the header cannot disclose credentials',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      const secret = 'sentinel-7f3a9c';
      var requests = 0;
      server.listen((request) async {
        requests++;
        await request.drain<void>();
        request.response.statusCode = 401;
        request.response.write(
          jsonEncode({'error': 'Invalid credential $secret'}),
        );
        await request.response.close();
      });
      final name = providers.keys.first;
      final env = {
        'HARNESS_CONFIG': '${root.path}/config.json',
        'HARNESS_STORE': '${root.path}/store',
        'MY_CREDENTIAL': secret,
      };
      final work = Directory('${root.path}/work')..createSync();
      final t = TestTerminal([
        ('you> ', 'hello'),
        ('you> ', '/config'),
        ('you> ', '/exit'),
      ]);
      final h = Harness(HarnessHost(t, Platform.operatingSystem, env, work));
      final setup = Harness(
        HarnessHost(TestTerminal([]), Platform.operatingSystem, env, work),
      );
      expect(
        await setup.run([
          'init',
          '--provider',
          name,
          '--api-key-env',
          'MY_CREDENTIAL',
          '--base-url',
          'http://127.0.0.1:${server.port}',
          '--non-interactive',
        ]),
        0,
      );
      expect(await h.run([]), 0);
      expect(requests, greaterThan(0));
      expect([...t.writes, ...t.errors].join(), isNot(contains(secret)));
      for (final file in root.listSync(recursive: true).whereType<File>()) {
        expect(
          utf8.decode(file.readAsBytesSync(), allowMalformed: true),
          isNot(contains(secret)),
        );
      }
      final rows = Session.history(
        SessionStore(Directory(env['HARNESS_STORE']!)).list().single,
      );
      expect(
        rows.lastWhere((r) => r['type'] == 'runFinished')['status'],
        'failed',
      );
    },
  );
}
