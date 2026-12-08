@Tags(['isolation'])
library;

import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  for (final family in ['openai', 'anthropic', 'gemini']) {
    test(
      'a checkout without $family analyzes and passes the remaining offline suite',
      () async {
        final manifest = jsonDecode(
          File('tool/adapters.json').readAsStringSync(),
        );
        final removed = (manifest[family]['paths'] as List)
            .cast<String>()
            .toSet();
        final copy = Directory.systemTemp.createTempSync();
        addTearDown(() => copy.deleteSync(recursive: true));
        final listing = await Process.run('git', ['ls-files', '-z']);
        expect(listing.exitCode, 0, reason: listing.stderr.toString());
        for (final path in listing.stdout.toString().split('\x00')) {
          if (path.isEmpty) continue;
          final file = File(path);
          if (!file.existsSync()) continue;
          final destination = File(p.join(copy.path, path));
          destination.parent.createSync(recursive: true);
          if (path == 'example/providers.dart' ||
              path == 'packages/harness_cli/lib/src/app/providers.dart') {
            destination.writeAsStringSync(
              file
                  .readAsLinesSync()
                  .where((s) => !s.contains('// adapter:$family'))
                  .join('\n'),
            );
          } else if (!removed.contains(path)) {
            file.copySync(destination.path);
          }
        }
        Future<String> dart(List<String> args, {bool cli = false}) async {
          final r = await Process.run(
            Platform.resolvedExecutable,
            args,
            workingDirectory: cli
                ? p.join(copy.path, "packages", "harness_cli")
                : copy.path,
          );
          expect(r.exitCode, 0, reason: '${r.stdout}\n${r.stderr}');
          return r.stdout.toString();
        }

        await dart(['pub', 'get', '--offline', '--enforce-lockfile']);
        await dart(['analyze', '--fatal-infos']);
        final registered = LineSplitter.split(
          await dart(['example/harness.dart', 'providers']),
        ).map((line) => jsonDecode(line)['name']).toList();
        expect(registered, [
          for (final p in ['openai', 'openai-responses', 'anthropic', 'gemini'])
            if (!p.startsWith(family)) p,
        ]);
        await dart([
          'pub',
          'get',
          '--offline',
          '--enforce-lockfile',
        ], cli: true);
        await dart(['analyze', '--fatal-infos'], cli: true);
        await dart([
          'test',
          '-x',
          'live',
          '--concurrency=2',
          '--timeout=90s',
        ], cli: true);
        final interactive = LineSplitter.split(
          await dart([
            'bin/harness.dart',
            'providers',
            '--config',
            p.join(copy.path, 'fixture-config.json'),
            '--store',
            p.join(copy.path, 'fixture-store'),
          ], cli: true),
        ).map((line) => jsonDecode(line)['name']).toList();
        expect(interactive, registered);
        await dart([
          'test',
          '--exclude-tags',
          'live,isolation',
          '--concurrency=2',
          '--timeout=90s',
          '-r',
          'expanded',
        ]);
      },
      timeout: const Timeout(Duration(minutes: 15)),
    );
  }
}
