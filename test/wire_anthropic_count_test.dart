import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';

void main() {
  test(
    'native input counting includes instructions and gates the reservation before generation',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/work')..createSync();
      final instructions = File('${root.path}/instructions')
        ..writeAsStringSync('Only report results.');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final paths = <String>[];
      server.listen((req) async {
        paths.add(req.uri.path);
        final body = jsonDecode(await utf8.decoder.bind(req).join());
        expect(body['system'], 'Only report results.');
        req.response.write('{"input_tokens":12000}');
        await req.response.close();
      });
      final store = '${root.path}/store';
      Future<ProcessResult> cli(List<String> args) => Process.run(
        Platform.resolvedExecutable,
        ['example/harness.dart', ...args, '--store', store],
        environment: {
          'ANTHROPIC_API_KEY': 'test',
          'ANTHROPIC_BASE_URL': 'http://127.0.0.1:${server.port}',
        },
      );
      final id = (await cli([
        'new',
        '--workspace',
        work.path,
      ])).stdout.toString().trim();
      final run = await cli([
        'send',
        '--id',
        id,
        '--model',
        'live',
        '--provider',
        'anthropic',
        '--instructions-file',
        instructions.path,
        '--token-count',
        'provider',
        '--token-budget',
        '3000',
        '--max-output-tokens',
        '256',
        '--message',
        'report',
      ]);
      expect(run.exitCode, 7, reason: run.stderr.toString());
      expect(paths, ['/v1/messages/count_tokens']);
    },
  );
  test(
    'heuristic budgeting includes native instructions before generation',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/work')..createSync();
      final instructions = File('${root.path}/instructions')
        ..writeAsStringSync('Only report results.' * 1000);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final paths = <String>[];
      server.listen((req) async {
        paths.add(req.uri.path);
        final body = jsonDecode(await utf8.decoder.bind(req).join());
        expect(body['system'], isNotEmpty);
        req.response.write('{"input_tokens":12000}');
        await req.response.close();
      });
      final store = '${root.path}/store';
      Future<ProcessResult> cli(List<String> args) => Process.run(
        Platform.resolvedExecutable,
        ['example/harness.dart', ...args, '--store', store],
        environment: {
          'ANTHROPIC_API_KEY': 'test',
          'ANTHROPIC_BASE_URL': 'http://127.0.0.1:${server.port}',
        },
      );
      final id = (await cli([
        'new',
        '--workspace',
        work.path,
      ])).stdout.toString().trim();
      final run = await cli([
        'send',
        '--id',
        id,
        '--model',
        'live',
        '--provider',
        'anthropic',
        '--instructions-file',
        instructions.path,
        '--token-budget',
        '3000',
        '--max-output-tokens',
        '256',
        '--message',
        'report',
      ]);
      expect(run.exitCode, 7, reason: run.stderr.toString());
      expect(paths, isEmpty);
    },
  );
}
