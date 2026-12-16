@Timeout(Duration(minutes: 2))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/runtime.dart' show Json, newId;
import 'package:flutter_agent_harness/session.dart';
import 'package:harness_cli/src/daemon/transport.dart';
import 'package:harness_cli/src/app/providers.dart' show providers;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  test(
    'compiled daemon delegates three tasks, resumes on intervention, and only merges reviewed work',
    () async {
      final temp = Directory.systemTemp.createTempSync(
        'harness-task-acceptance-',
      );
      final root = temp.resolveSymbolicLinksSync();
      addTearDown(() => temp.deleteSync(recursive: true));
      var binary = Platform.environment['HARNESS_ACCEPTANCE_BINARY'];
      if (binary == null) {
        binary = p.join(root, 'harness');
        final result = await Process.run(Platform.resolvedExecutable, [
          'compile',
          'exe',
          'bin/harness.dart',
          '-o',
          binary,
        ]);
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
      }
      final workspace = Directory(p.join(root, 'main'))..createSync();
      final store = Directory(p.join(workspace.path, 'store'));
      String git(List<String> args) {
        final result = Process.runSync(
          '/usr/bin/git',
          args,
          workingDirectory: workspace.path,
        );
        expect(result.exitCode, 0, reason: '${result.stderr}');
        return (result.stdout as String).trim();
      }

      git(['init', '-q']);
      File(
        p.join(workspace.path, '.git', 'info', 'exclude'),
      ).writeAsStringSync('\n/store/\n', mode: FileMode.append);
      File(
        p.join(workspace.path, 'shared.txt'),
      ).writeAsStringSync('original\n');
      git(['add', '.']);
      git([
        '-c',
        'user.name=Fixture',
        '-c',
        'user.email=test@localhost',
        'commit',
        '-qm',
        'base',
      ]);
      final base = git(['rev-parse', 'HEAD']);
      final session = p.basename(SessionStore(store).create(workspace).path);

      final reviewer = Completer<void>();
      final successfulWrites = <String, List<int>>{};
      final provider = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        if (!reviewer.isCompleted) reviewer.complete();
        await provider.close(force: true);
      });
      provider.listen((request) async {
        request.response.headers.contentType = ContentType.json;
        if (request.method != 'POST') {
          request.response.write(
            jsonEncode({
              'data': [
                {'id': 'task-test'},
              ],
            }),
          );
        } else {
          final input =
              jsonDecode(await utf8.decoder.bind(request).join()) as Json;
          request.response.write(
            jsonEncode(await reply(input, reviewer.future, successfulWrites)),
          );
        }
        await request.response.close();
      });

      final config = File(p.join(root, 'config.json'))
        ..writeAsStringSync(
          jsonEncode({
            'schemaVersion': 2,
            'connections': {
              'fixture': {
                'protocol': 'openai',
                'baseUrl': 'http://127.0.0.1:${provider.port}/v1',
                'apiKeyEnv': 'TASK_TEST_FIXTURE_KEY',
                'stream': false,
              },
            },
          }),
        );
      final daemon = await Process.start(
        binary,
        ['daemon', 'serve', '--store', store.path],
        environment: {'TASK_TEST_FIXTURE_KEY': '874125'},
      );
      final output = StringBuffer();
      daemon.stdout.transform(utf8.decoder).listen(output.write);
      daemon.stderr.transform(utf8.decoder).listen(output.write);
      var stopped = false;
      addTearDown(() async {
        if (!stopped) {
          daemon.kill();
          await daemon.exitCode.timeout(const Duration(seconds: 10));
        }
      });
      final endpoint = DaemonEndpoint(store.path);
      await until(() => endpoint.file('daemon.json').existsSync());
      final client = await endpoint.ensureRunning(start: false);
      final follower = await endpoint.ensureRunning(start: false);
      addTearDown(client.close);
      addTearDown(follower.close);
      expect((await client.call('daemon.ping'))['pid'], daemon.pid);
      final events = <Json>[];
      var closingFeed = false;
      final feed = follower
          .events({'sessionId': session})
          .listen(
            events.add,
            onError: (Object error, StackTrace stack) {
              if (!closingFeed) Zone.current.handleUncaughtError(error, stack);
            },
          );
      Future<void> closeFeed() async {
        if (closingFeed) return;
        closingFeed = true;
        follower.close();
        await feed.cancel();
      }

      addTearDown(closeFeed);
      await until(() => events.any((event) => event['kind'] == 'ready'));

      Future<Json> turn(String text) async =>
          await client.call('session.turn', {
                'sessionId': session,
                'requestId': newId(),
                'text': text,
                'cwd': workspace.path,
                'config': config.path,
                'model': 'fixture/task-test',
                'permissionMode': 'default',
                'resume': false,
                'images': [],
              })
              as Json;
      Future<List<Json>> list() async =>
          (await client.call('task.list', {'sessionId': session}) as List)
              .cast<Json>();
      final journal = Directory(p.join(store.path, session));
      final parent = turn('delegate three');
      final parentResult = Capture(parent);
      await until(
        () => Session.history(journal).any(
          (row) =>
              row['type'] == 'runPaused' && row['reason'] == 'awaitingTasks',
        ),
      );
      await until(() => !SessionWriter.active(journal));
      expect(parentResult.complete, isFalse);
      await untilAsync(
        () async =>
            (await list())
                .where((task) => task['state'] == 'waiting_approval')
                .length ==
            2,
      );
      reviewer.complete();
      expect(
        await parentResult.result,
        containsPair('answer', 'parent resumed'),
      );
      expect(
        Session.history(journal).where((row) => row['type'] == 'runResumed'),
        hasLength(1),
      );

      final waiting = await list();
      final research = waiting.singleWhere(
        (task) => task['taskTitle'] == 'research',
      );
      expect(research, containsPair('state', 'succeeded'));
      expect(research, containsPair('workspaceMode', 'inherit_readonly'));
      expect(research, containsPair('permissionMode', 'plan'));
      expect(research, containsPair('output', 'reviewed original'));
      final writers = waiting
          .where((task) => task['state'] == 'waiting_approval')
          .toList();
      expect(writers, hasLength(2));
      Json approve(Json task, [String grant = 'once']) {
        final approval = task['approval'] as Json;
        expect(approval['taskId'], task['taskId']);
        expect(approval['taskTitle'], task['taskTitle']);
        expect(
          task['permissionMode'],
          'default',
        ); // A model asked for bypassPermissions.
        return {
          'sessionId': session,
          'approvalId': approval['approvalId'],
          'payloadDigest': approval['payloadDigest'],
          'origin': approval['origin'],
          'grant': grant,
        };
      }

      final approvalIds = {
        for (final writer in writers) writer['approval']['approvalId']: writer,
      };
      Json? shownApproval() => events
          .where(
            (event) =>
                event['kind'] == 'approval' &&
                approvalIds.containsKey(event['value']['approvalId']),
          )
          .firstOrNull;
      await until(() => shownApproval() != null);
      final firstTask = approvalIds[shownApproval()!['value']['approvalId']]!;
      final secondTask = writers.singleWhere((writer) => writer != firstTask);
      final first = approve(firstTask);
      final receipts = await Future.wait([
        client.call('approval.submit', first),
        follower.call('approval.submit', first),
      ]);
      expect(
        receipts.map((item) => item['receipt']),
        unorderedEquals(['applied', 'duplicate']),
      );
      expect(
        await follower.call('approval.submit', {...first, 'grant': 'deny'}),
        {'receipt': 'conflict'},
      );
      expect(await client.call('approval.submit', approve(secondTask)), {
        'receipt': 'applied',
      });
      await untilAsync(
        () async =>
            (await list()).every((task) => task['state'] == 'succeeded'),
      );

      final tasks = await list();
      final left = tasks.singleWhere((task) => task['taskTitle'] == 'left');
      final right = tasks.singleWhere((task) => task['taskTitle'] == 'right');
      Directory tree(Json task) =>
          Directory(p.join(store.path, 'worktrees', task['taskId']));
      for (final (task, steps) in [(left, 12), (right, 24)]) {
        expect(task['progress'], {'completedTools': steps});
        expect(task['output'], 'wrote ${task['taskTitle']}');
        expect(successfulWrites[task['taskTitle']], [12]);
      }
      expect(left['artifacts']['changedFiles'], ['left.txt']);
      expect(right['artifacts']['changedFiles'], ['right.txt']);
      expect(left['artifacts']['diffSummary'], contains('left.txt'));
      expect(
        left['artifacts']['branchRef'],
        isNot(right['artifacts']['branchRef']),
      );
      expect(
        git(['show', '${left['artifacts']['branchRef']}:left.txt']),
        'left',
      );
      expect(
        git(['show', '${right['artifacts']['branchRef']}:right.txt']),
        'right',
      );
      expect(File(p.join(tree(left).path, 'right.txt')).existsSync(), isFalse);
      expect(File(p.join(tree(right).path, 'left.txt')).existsSync(), isFalse);
      expect(git(['status', '--porcelain']), isEmpty);
      expect(git(['rev-parse', 'HEAD']), base);

      Future<ProcessResult> merge(String reviewedTree) => Process.run(binary!, [
        'task',
        'merge',
        left['taskId'],
        reviewedTree,
        '--store',
        store.path,
        '--session',
        session,
        '--config',
        config.path,
      ]);
      expect((await merge('wrong-tree')).exitCode, isNot(0));
      final reviewed = left['artifacts']['tree'] as String;
      final merged = await merge(reviewed);
      expect(merged.exitCode, 0, reason: merged.stderr.toString());
      expect(jsonDecode(merged.stdout)['commit'], git(['rev-parse', 'HEAD']));
      expect(
        File(p.join(workspace.path, 'left.txt')).readAsStringSync(),
        'left\n',
      );
      expect(File(p.join(workspace.path, 'right.txt')).existsSync(), isFalse);
      expect(tree(left).existsSync(), isFalse);
      expect(
        git([
          'branch',
          '--list',
          left['artifacts']['branchRef'].toString().substring(11),
        ]),
        isEmpty,
      );

      expect(
        await turn('delegate cancel'),
        containsPair('answer', 'parent resumed'),
      );
      await untilAsync(
        () async => (await list()).any(
          (row) =>
              row['taskTitle'] == 'cancel' &&
              row['state'] == 'waiting_approval',
        ),
      );
      final pending = (await list()).singleWhere(
        (row) => row['taskTitle'] == 'cancel',
      );
      final pendingId = pending['taskId'] as String;
      expect(tree(pending).existsSync(), isTrue);
      final cancelled = await client.call('task.cancel', {
        'sessionId': session,
        'taskId': pendingId,
      });
      expect(cancelled, containsPair('state', 'cancelled'));
      expect(cancelled, containsPair('worktreePending', false));
      expect(tree(pending).existsSync(), isFalse);
      expect(
        git(['branch', '--list', 'harness/task-${pendingId.substring(0, 16)}']),
        isEmpty,
      );
      expect(await follower.call('approval.submit', approve(pending)), {
        'receipt': 'cancelled',
      });
      expect(git(['status', '--porcelain']), isEmpty);

      await turn('structured reviewer');
      await untilAsync(
        () async => (await list()).any(
          (e) => e['taskTitle'] == 'structured' && e['state'] == 'succeeded',
        ),
      );
      expect(
        (await list()).singleWhere(
          (e) => e['taskTitle'] == 'structured',
        )['output'],
        {'value': '[redacted]'},
      );
      for (final f
          in store
              .listSync(recursive: true, followLinks: false)
              .whereType<File>()
              .where((f) => f.path.endsWith('.jsonl'))) {
        expect(f.readAsStringSync(), isNot(contains('"value":874125')));
      }
      await closeFeed();
      await client.call('daemon.stop');
      expect(
        await daemon.exitCode.timeout(const Duration(seconds: 10)),
        0,
        reason: output.toString(),
      );
      stopped = true;
      final process = Process.runSync('/bin/ps', [
        '-p',
        '${daemon.pid}',
        '-o',
        'comm=',
      ]);
      expect((process.stdout as String).trim(), isNot(binary));
      expect(endpoint.file('daemon.pid').existsSync(), isFalse);
    },
    skip: !providers.containsKey('openai')
        ? 'Requires the OpenAI Chat loopback fixture.'
        : !Platform.isMacOS,
  );
}

class Capture {
  Capture(Future<Json> future) {
    result = future.whenComplete(() => complete = true);
    // Keep a failed RPC available to the assertion even while polling.
    unawaited(result.then<void>((_) {}, onError: (Object _, StackTrace _) {}));
  }
  late final Future<Json> result;
  bool complete = false;
}

Future<void> until(bool Function() condition) =>
    untilAsync(() async => condition());

Future<void> untilAsync(Future<bool> Function() condition) async {
  final watch = Stopwatch()..start();
  while (!await condition()) {
    if (watch.elapsed > const Duration(seconds: 12))
      fail('Timed out waiting for acceptance condition');
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

Future<Json> reply(
  Json input,
  Future<void> reviewer,
  Map<String, List<int>> successfulWrites,
) async {
  final messages = (input['messages'] as List).cast<Json>();
  final lastUser = messages.lastIndexWhere((row) => row['role'] == 'user');
  final user = messages[lastUser]['content'] as String;
  final results = messages
      .skip(lastUser + 1)
      .where((row) => row['role'] == 'tool')
      .toList();
  final schemas = (input['tools'] as List? ?? [])
      .map((tool) => tool['function']['name'])
      .toSet();
  final calls = <Json>[];
  var answer = 'parent resumed';
  void offer(String name, Json args) {
    expect(schemas, contains(name));
    calls.add({
      'id': newId(),
      'type': 'function',
      'function': {'name': name, 'arguments': jsonEncode(args)},
    });
  }

  void delegate(String title, String prompt, {bool readOnly = false}) {
    offer('task_dispatch', {
      'target': readOnly ? 'subagent:reviewer' : 'subagent:coder',
      'title': title,
      'prompt': prompt,
      'workspaceMode': readOnly ? 'inherit_readonly' : 'worktree',
      'permissionMode': readOnly ? 'plan' : 'bypassPermissions',
    });
  }

  if (user == 'delegate three') {
    if (results.isEmpty) {
      delegate('research', 'review shared', readOnly: true);
      delegate('left', 'write left');
      delegate('right', 'write right');
    } else if (results.length == 3) {
      offer('task_wait', {
        'taskIds': [
          for (final row in results)
            (jsonDecode(row['content']) as Json)['taskId'],
        ],
        'mode': 'all',
      });
    }
  } else if (user == 'structured reviewer') {
    if (results.isEmpty)
      offer('task_dispatch', {
        'target': 'subagent:reviewer',
        'title': 'structured',
        'prompt': 'inspect fixture',
        'workspaceMode': 'inherit_readonly',
        'outputSchema': {'type': 'object'},
      });
  } else if (user == 'inspect fixture') {
    answer = '{"value":874125}';
  } else if (user == 'delegate cancel') {
    if (results.isEmpty) delegate('cancel', 'write cancel');
  } else if (user == 'review shared') {
    expect(schemas, isNot(contains('write_file')));
    expect(schemas, isNot(contains('run_shell')));
    if (results.isEmpty) {
      await reviewer;
      offer('read_file', {'path': 'shared.txt'});
    } else {
      expect(
        (jsonDecode(results.last['content']) as Json)['content'],
        'original\n',
      );
      answer = 'reviewed original';
    }
  } else if (user.startsWith('write ')) {
    final name = user.substring(6);
    expect(schemas, isNot(contains('run_shell')));
    if (name == 'left' || name == 'right') {
      final step = results.length;
      final limit = name == 'left' ? 12 : 24;
      if (step > 0) {
        final last = results.last;
        final result = jsonDecode(last['content']) as Json;
        final calls = messages[messages.length - 2]['tool_calls'] as List;
        final call = calls.single as Json;
        expect(last['tool_call_id'], call['id']);
        if (call['function']['name'] == 'write_file') {
          expect(step, 12);
          expect(result['status'], 'ok');
          (successfulWrites[name] ??= []).add(step);
        } else {
          expect(call['function']['name'], 'read_file');
          expect(result['content'], step < 12 ? 'original\n' : '$name\n');
        }
      }
      if (step < 11) {
        offer('read_file', {'path': 'shared.txt'});
      } else if (step == 11) {
        offer('write_file', {'path': '$name.txt', 'content': '$name\n'});
      } else if (step < limit) {
        offer('read_file', {'path': '$name.txt'});
      } else {
        expect(step, limit);
        answer = 'wrote $name';
      }
    } else if (results.isEmpty) {
      offer('write_file', {'path': '$name.txt', 'content': '$name\n'});
    } else {
      expect((jsonDecode(results.last['content']) as Json)['status'], 'ok');
      answer = 'wrote $name';
    }
  } else {
    fail('Unexpected fixture prompt');
  }
  return {
    'choices': [
      {
        'index': 0,
        'message': {
          'role': 'assistant',
          'content': calls.isEmpty ? answer : null,
          if (calls.isNotEmpty) 'tool_calls': calls,
        },
        'finish_reason': calls.isEmpty ? 'stop' : 'tool_calls',
      },
    ],
    'usage': {'prompt_tokens': 128, 'completion_tokens': 16},
  };
}
