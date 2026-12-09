@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/rules.dart';
import 'package:flutter_agent_harness/runtime.dart' show newId;
import 'package:flutter_agent_harness/session.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

typedef Json = Map<String, dynamic>;

void main() {
  test('normal CLI preserves scoped memory across process restarts', () async {
    final root = Directory.systemTemp.createTempSync('harness-memory-cli-');
    addTearDown(() => root.deleteSync(recursive: true));
    final workspace = Directory(p.join(root.path, 'workspace'))..createSync();
    final foreign = Directory(p.join(root.path, 'foreign'))..createSync();
    final store = SessionStore(Directory(p.join(workspace.path, 'store')));
    final config = p.join(root.path, 'config.json');
    final executable = p.join(root.path, 'harness');
    const declaredSecret = 'synthetic-mcp-hidden-setting';
    const namedSecret = 'synthetic-mcp-forwarded-setting';
    final compiled = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'exe',
      'bin/harness.dart',
      '-o',
      executable,
    ]);
    expect(
      compiled.exitCode,
      0,
      reason: '${compiled.stdout}\n${compiled.stderr}',
    );

    Future<({int code, String output, String diagnostics})> run(
      List<String> args, {
      String input = '',
      Directory? cwd,
    }) async {
      final process = await Process.start(
        executable,
        [
          ...args,
          '--config',
          config,
          '--store',
          store.directory.path,
          '--workspace',
          (cwd ?? workspace).path,
        ],
        environment: {
          'HARNESS_FIXTURE_VALUE': declaredSecret,
          'HARNESS_FIXTURE_TOKEN': namedSecret,
        },
      );
      final output = process.stdout.transform(utf8.decoder).join();
      final diagnostics = process.stderr.transform(utf8.decoder).join();
      process.stdin.write(input);
      await process.stdin.close();
      return (
        code: await process.exitCode,
        output: await output,
        diagnostics: await diagnostics,
      );
    }

    final normal = await run([
      '--standalone',
      '--plain',
      '--model',
      'scripted:test',
    ], input: 'hello\n/exit\n');
    expect(normal.code, 0, reason: normal.diagnostics);
    final session = store.list().single;
    final sessionId = p.basename(session.path);
    final sibling = p.basename(store.create(workspace).path);
    final other = p.basename(store.create(foreign).path);
    const operation = '12345678123456781234567812345678';
    final diagnostics = StringBuffer();

    Future<({int code, String output, String diagnostics})> invoke(
      String command, {
      String input = '',
      List<String> options = const [],
      String? scope,
      Directory? cwd,
    }) async {
      final result = await run(
        ['memory', command, '--session', scope ?? sessionId, ...options],
        input: input,
        cwd: cwd,
      );
      diagnostics.write(result.diagnostics);
      return result;
    }

    Json ok(({int code, String output, String diagnostics}) result) {
      expect(result.code, 0, reason: result.diagnostics);
      return jsonDecode(result.output) as Json;
    }

    File(config).writeAsStringSync(
      jsonEncode({
        'schemaVersion': 2,
        'capabilities': {
          workspace.resolveSymbolicLinksSync(): {
            'mcp': {
              'fixture': {
                'executable': executable,
                'secretEnv': ['HARNESS_FIXTURE_VALUE'],
                'passEnv': ['HARNESS_FIXTURE_TOKEN'],
              },
            },
          },
        },
      }),
    );
    for (final secret in [declaredSecret, namedSecret]) {
      final rejected = await invoke(
        'remember',
        input: 'prefix $secret suffix\ny\n',
      );
      expect(rejected.code, 1);
      expect(rejected.output, isEmpty);
      expect(rejected.diagnostics, contains('invalidMemoryArguments'));
      expect(rejected.diagnostics, isNot(contains(secret)));
    }
    expect(
      Directory(p.join(store.directory.path, 'memory-v1')).existsSync(),
      isFalse,
    );

    final denied = await invoke('remember', input: 'denied canary\nn\n');
    expect(denied.code, 1);
    expect(denied.diagnostics, contains('memoryDenied'));
    final first = ok(
      await invoke(
        'remember',
        input: 'original canary\ny\n',
        options: ['--request', operation],
      ),
    );
    final id = first['id'] as String;
    List<String> ref(int revision) => ['--id', id, '--revision', '$revision'];
    expect(first, {'status': 'ok', 'id': id, 'revision': 1});
    final recalled = ok(await invoke('recall', input: 'canary\n'));
    final record = (recalled['matches'] as List).single as Json;
    expect(record['text'], 'original canary');
    expect(record['provenance'], containsPair('session', sessionId));
    expect(record['provenance'], containsPair('operation', operation));

    final branchPoint =
        Session.history(
              session,
            ).firstWhere((row) => Session.messageAt(row) == 'hello')['sequence']
            as int;
    final fork = p.basename(
      store.branch(workspace, sessionId, branchPoint).path,
    );
    for (final scope in [sibling, fork, other]) {
      final cwd = scope == other ? foreign : workspace;
      expect(
        ok(
          await invoke('recall', input: 'canary\n', scope: scope, cwd: cwd),
        )['matches'],
        isEmpty,
      );
      final replay = await invoke(
        'replay',
        options: ref(1),
        scope: scope,
        cwd: cwd,
      );
      expect(replay.code, 1);
      expect(replay.diagnostics, contains('memoryNotFound'));
    }
    expect((await invoke('replay', options: ref(1), cwd: foreign)).code, 1);
    expect((await invoke('recall', options: ['--role', 'owner'])).code, 1);

    final updates = await Future.wait([
      for (final text in ['corrected canary A', 'corrected canary B'])
        invoke('correct', input: '$text\ny\n', options: ref(1)),
    ]);
    expect(updates.map((result) => result.code), unorderedEquals([0, 1]));
    expect(
      updates.singleWhere((result) => result.code == 1).diagnostics,
      contains('memoryRevisionConflict'),
    );
    ok(await invoke('maintain'));
    expect((await invoke('replay', options: ref(1))).code, 1);
    expect(ok(await invoke('recall', input: 'original\n'))['matches'], isEmpty);
    expect(
      ok(await invoke('replay', options: ref(2)))['record']['text'],
      startsWith('corrected canary'),
    );

    final policy = RuleStore(
      Directory(p.join(store.directory.path, 'policy')),
      workspace.resolveSymbolicLinksSync(),
    );
    final pending = File(
      p.join(
        Directory(p.join(store.directory.path, 'memory-v1'))
            .listSync()
            .whereType<Directory>()
            .singleWhere(
              (dir) => File(p.join(dir.path, 'snapshot.json')).existsSync(),
            )
            .path,
        'pending.json',
      ),
    )..writeAsStringSync('interrupted staging');
    final rule = policy.add({
      'effect': 'deny',
      'scope': {'kind': 'any'},
    }, newId());
    final deniedMaintenance = await invoke('maintain');
    expect(deniedMaintenance.code, 1);
    expect(deniedMaintenance.diagnostics, contains('memoryDenied'));
    expect(pending.readAsStringSync(), 'interrupted staging');
    policy.revoke(rule['ruleId'], newId());
    ok(await invoke('maintain'));
    expect(pending.existsSync(), isFalse);

    final jobs = await Future.wait([
      invoke('forget', input: 'y\n', options: ref(2)),
      invoke('maintain'),
    ]);
    expect(jobs.map((result) => result.code), [0, 0]);
    ok(await invoke('maintain'));
    expect((await invoke('replay', options: ref(2))).code, 1);
    expect(ok(await invoke('recall', input: 'canary\n'))['matches'], isEmpty);
    final duplicate = ok(
      await invoke(
        'remember',
        input: 'original canary\ny\n',
        options: ['--request', operation],
      ),
    );
    expect(duplicate, {...first, 'duplicate': true});
    expect(ok(await invoke('recall', input: 'canary\n'))['matches'], isEmpty);

    final files = store.directory
        .listSync(recursive: true)
        .whereType<File>()
        .where(
          (file) => file.path.endsWith('.json') || file.path.endsWith('.jsonl'),
        );
    for (final file in files) {
      expect(
        file.readAsStringSync(),
        isNot(contains(RegExp('canary|$declaredSecret|$namedSecret'))),
        reason: p.basename(file.path),
      );
    }
    expect(diagnostics.toString(), isNot(contains('canary')));
  }, skip: !(Platform.isMacOS || Platform.isLinux));
}
