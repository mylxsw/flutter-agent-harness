@TestOn('mac-os || linux')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/adapters/acp.dart';
import 'package:flutter_agent_harness/adapters/cli.dart';
import 'package:flutter_agent_harness/adapters/http.dart';
import 'package:flutter_agent_harness/adapters/storage.dart';
import 'package:flutter_agent_harness/external_agent.dart';
import 'package:flutter_agent_harness/runtime.dart' show Json;
import 'package:flutter_agent_harness/watcher.dart';
import 'package:flutter_agent_harness/src/graph_files.dart';
import 'package:test/test.dart';

final _fixture = File('test/fixtures/external_agent.dart').absolute.path;
final _dart = Platform.resolvedExecutable;
final _protocol = File('test/fixtures/external_protocol.py').absolute.path;

String _quote(String text) => "'${text.replaceAll("'", "'\"'\"'")}'";

Future<T> _until<T>(FutureOr<T?> Function() check, {int seconds = 10}) async {
  final elapsed = Stopwatch()..start();
  while (elapsed.elapsed.inSeconds < seconds) {
    final value = await check();
    if (value != null) return value;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  throw TimeoutException('Fixture condition not reached after ${seconds}s');
}

void main() {
  late Directory root, workspace;
  late File wrapper;
  setUp(() {
    root = Directory.systemTemp.createTempSync('external-agent-test');
    workspace = Directory('${root.path}/workspace')..createSync();
    wrapper = File('${root.path}/fixture.sh')
      ..writeAsStringSync(
        '#!/bin/sh\nexec python3 ${_quote(_protocol)} "\$@"\n',
      );
    expect(Process.runSync('/bin/chmod', ['700', wrapper.path]).exitCode, 0);
    addTearDown(() {
      root.deleteSync(recursive: true);
    });
  });

  ExternalDispatch request({
    String key = 'test',
    String prompt = 'read sample',
  }) => ExternalDispatch(key: key, prompt: prompt, workspace: workspace.path);

  CliAgentAdapter cli() => CliAgentAdapter(
    directory: Directory('${root.path}/cli'),
    executable: wrapper.path,
    protocol: ExternalCliProtocol.harness,
  );

  AcpAgentAdapter acp() => AcpAgentAdapter(
    directory: Directory('${root.path}/acp'),
    executable: 'python3',
    arguments: [_protocol, 'acp'],
  );

  Future<ExternalObservation> pending(
    ExternalAgentAdapter adapter,
    ExternalReceipt receipt,
    TaskState state,
  ) => _until(() async {
    final row = await adapter.poll(receipt);
    return row.state == state ? row : null;
  });

  test('watch storage replaces private records and cleans a failed rename', () {
    final store = privateDirectory(Directory('${root.path}/watch'));
    final watch = File('${store.path}/record.json');
    writeExternalJson(watch, {'state': 'running'});
    writeExternalJson(watch, {'state': 'succeeded'});
    expect(readExternalJson(watch), {'state': 'succeeded'});
    expect(watch.statSync().mode & 0x1ff, 0x180);

    final directory = Directory('${store.path}/occupied')..createSync();
    expect(
      () => writeExternalJson(File(directory.path), {'state': 'failed'}),
      throwsA(isA<FileSystemException>()),
    );
    expect(
      store.listSync().map((entry) => entry.path),
      unorderedEquals([watch.path, directory.path]),
    );
  });

  test(
    'CLI supervisor cancels a process group and binds idempotency to the dispatch',
    () async {
      final adapter = cli();
      final spec = request();
      addTearDown(() => adapter.cancel(spec.key, null));
      final results = await Future.wait([
        adapter.dispatch(spec),
        adapter.dispatch(spec),
      ]);
      final receipt = results.first;
      expect(results.last.id, receipt.id);
      expect((await adapter.recover(spec.key))!.id, receipt.id);
      await expectLater(
        adapter.dispatch(request(prompt: 'conflict')),
        throwsStateError,
      );
      final file = File('${workspace.path}/child.pid');
      final pid = await _until(
        () => file.existsSync()
            ? int.tryParse(file.readAsStringSync().trim())
            : null,
      );
      final running = await pending(adapter, receipt, TaskState.running);
      expect(running.data['sessionId'], 'cli-fixture');
      expect(running.data['pid'], isA<int>());
      await adapter.cancel(spec.key, receipt);
      await pending(adapter, receipt, TaskState.cancelled);
      await _until(() async {
        final result = await Process.run('/bin/ps', [
          '-p',
          '$pid',
          '-o',
          'stat=',
        ]);
        return result.exitCode != 0 ||
                (result.stdout as String).trim().startsWith('Z')
            ? true
            : null;
      });
      expect(File('${workspace.path}/starts').readAsLinesSync(), ['start']);
    },
  );

  for (final restart in [false, true]) {
    test(
      'known CLI reservation contention retries one child (restart: $restart)',
      () async {
        final adapter = cli();
        final directory = Directory('${root.path}/watch');
        TaskWatcher open() => TaskWatcher(directory, {'cli': adapter})..start();
        var watcher = open();
        addTearDown(() => watcher.close());
        final lock = lockGraphDirectory('${root.path}/cli')!;
        late String id;
        try {
          id = watcher.dispatch(
            target: 'cli',
            parent: 'parent',
            idempotencyKey: 'contention',
            prompt: 'read sample',
            workspace: workspace.path,
            options: WatchOptions(interval: const Duration(milliseconds: 30)),
          );
          final file = File('${directory.path}/$id.json');
          await _until(
            () =>
                (jsonDecode(file.readAsStringSync())
                        as Json)['retryDispatch'] ==
                    null
                ? null
                : true,
          );
          expect(watcher.status(id)!.containsKey('retryDispatch'), false);
          expect(await adapter.recover(id), isNull);
          if (restart) watcher.close();
        } finally {
          closeGraphLock(lock);
        }
        if (restart) watcher = open();
        addTearDown(() => watcher.cancel(id));
        final started = File('${workspace.path}/starts');
        await _until(() => started.existsSync() ? true : null);
        File('${workspace.path}/finish').createSync();
        await _until(() => watcher.activeTaskIds.isEmpty ? true : null);
        expect(started.readAsLinesSync(), ['start']);
        expect(
          watcher.pendingWakeups.single.observation.state,
          TaskState.succeeded,
        );
        expect(
          (jsonDecode(File('${directory.path}/$id.json').readAsStringSync())
                  as Json)
              .containsKey('retryDispatch'),
          false,
        );
      },
    );
  }

  // macOS ships a Python without os.waitid, which takes the kqueue path.
  final interpreters = [
    'python3',
    if (File('/usr/bin/python3').existsSync()) '/usr/bin/python3',
  ];
  for (final python in interpreters) {
    test('CLI supervisor records the exit of its child ($python)', () async {
      File('${workspace.path}/finish').createSync();
      final adapter = CliAgentAdapter(
        directory: Directory('${root.path}/cli'),
        executable: wrapper.path,
        protocol: ExternalCliProtocol.harness,
        python: python,
      );
      final receipt = await adapter.dispatch(request());
      final done = await pending(adapter, receipt, TaskState.succeeded);
      expect(done.data['exitCode'], 0);
      expect(done.data['answer'], 'read sample');
    });

    test('CLI supervisor records an immediate failure ($python)', () async {
      final adapter = CliAgentAdapter(
        directory: Directory('${root.path}/cli'),
        executable: '/usr/bin/false',
        protocol: ExternalCliProtocol.harness,
        python: python,
      );
      final receipt = await adapter.dispatch(request());
      final done = await pending(adapter, receipt, TaskState.failed);
      expect(done.data['exitCode'], 1);
    });
  }

  test(
    'SIGKILL and restart restore the existing CLI job and wake the parent once',
    () async {
      Future<Process> start(String mode) {
        final compiled = Platform.environment['PHASE2C_WATCHER'];
        return Process.start(compiled ?? _dart, [
          if (compiled == null) _fixture,
          'watch',
          root.path,
          wrapper.path,
          workspace.path,
          mode,
        ]);
      }

      final starts = File('${workspace.path}/starts');
      final finish = File('${workspace.path}/finish');
      final original = await start('initial');
      addTearDown(() async {
        original.kill(ProcessSignal.sigkill);
        finish.createSync();
        await original.exitCode;
      });
      final originalError = original.stderr.transform(utf8.decoder).join();
      final admission = await original.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first
          .timeout(const Duration(seconds: 35));
      await _until(() => starts.existsSync() ? true : null);
      expect(original.kill(ProcessSignal.sigkill), true);
      final killed = await original.exitCode;
      expect(killed, -9, reason: await originalError);
      final id = (jsonDecode(admission) as Json)['id'] as String;
      final row = File('${root.path}/watch/$id.json');
      expect(
        (jsonDecode(row.readAsStringSync()) as Json)['watch']['active'],
        true,
      );
      expect((jsonDecode(row.readAsStringSync()) as Json)['receipt'], isNull);
      final restored = await start('restore');
      addTearDown(() async {
        restored.kill(ProcessSignal.sigkill);
        await restored.exitCode;
      });
      restored.stderr.drain<void>().ignore();
      final output = restored.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .map((line) => jsonDecode(line) as Json)
          .toList();
      finish.createSync();
      final events = await output.timeout(const Duration(seconds: 35));
      expect(await restored.exitCode, 0);
      expect(events, [
        {'id': id},
        containsPair('parent', 'parent'),
      ]);
      expect(events.last['state'], 'succeeded');
      expect(events.last['data']['answer'], 'restored');
      expect(events.last['inMemory'], false);
      expect(events.last['onDisk'], false);
      expect(starts.readAsLinesSync(), ['start']);
      print(
        'Restart: writer exit=$killed, parent=${events.last['parent']}, '
        'dispatches=${starts.readAsLinesSync().length}, inMemory=false, onDisk=false',
      );
    },
  );

  test(
    'ACP streams session progress and forwards a selected permission',
    () async {
      final adapter = acp();
      final spec = request();
      addTearDown(() => adapter.cancel(spec.key, null));
      final receipt = await adapter.dispatch(spec);
      expect((await adapter.dispatch(spec)).id, receipt.id);
      await expectLater(
        adapter.dispatch(request(prompt: 'conflict')),
        throwsStateError,
      );
      expect((await adapter.recover(spec.key))?.id, receipt.id);
      final approval = await pending(
        adapter,
        receipt,
        TaskState.waitingApproval,
      );
      expect(approval.data['sessionId'], 'fixture-acp');
      expect(approval.data['answer'], 'ready');
      final item = (approval.data['approvals'] as List).single as Json;
      final first = item['requestId'] as String;
      await expectLater(
        adapter.answerApproval(receipt, 'stale', 'yes'),
        throwsStateError,
      );
      await expectLater(
        adapter.answerApproval(receipt, first, 'always'),
        throwsArgumentError,
      );
      await adapter.answerApproval(receipt, first, 'yes');
      final second = await _until<String>(() async {
        final update = await adapter.poll(receipt);
        final approvals = update.data['approvals'] as List?;
        return approvals?.single['requestId'] as String?;
      });
      expect(second, isNot(first));
      await expectLater(
        adapter.answerApproval(receipt, first, 'yes'),
        throwsStateError,
      );
      expect(File('${workspace.path}/acp-second-choice').existsSync(), isFalse);
      await adapter.answerApproval(receipt, second, 'yes');
      final complete = await pending(adapter, receipt, TaskState.succeeded);
      expect(complete.data['stopReason'], 'end_turn');
      expect(
        jsonDecode(File('${workspace.path}/acp-choice').readAsStringSync()),
        {'outcome': 'selected', 'optionId': 'yes'},
      );
      print(
        'ACP fixture: session/update, permission forwarded, stopReason=end_turn',
      );
    },
  );

  test(
    'ACP session/cancel dismisses an outstanding permission request',
    () async {
      final adapter = acp();
      final receipt = await adapter.dispatch(request());
      await pending(adapter, receipt, TaskState.waitingApproval);
      expect((await acp().poll(receipt)).data['reason'], 'acpTransportLost');
      await adapter.cancel('test', receipt);
      final complete = await pending(adapter, receipt, TaskState.cancelled);
      expect(complete.state, TaskState.cancelled);
      expect(
        File('${workspace.path}/acp-cancel').readAsStringSync(),
        'fixture-acp',
      );
      expect(
        jsonDecode(File('${workspace.path}/acp-choice').readAsStringSync()),
        {'outcome': 'cancelled'},
      );
      print('ACP fixture: session/cancel forwarded, permission dismissed');
    },
  );

  test(
    'an adapter cancellation before dispatch prevents a subsequent launch',
    () async {
      for (final adapter in <ExternalAgentAdapter>[cli(), acp()]) {
        final spec = request(key: 'pre-cancel');
        await adapter.cancel(spec.key, null);
        final receipt = await adapter.dispatch(spec);
        expect((await adapter.poll(receipt)).state, TaskState.cancelled);
      }
      expect(File('${workspace.path}/starts').existsSync(), false);
    },
  );

  test(
    'HTTP refuses redirects and invalid status, and recovers a keyed receipt',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var dispatches = 0, unexpected = 0;
      bool cancelled = false;
      server.listen((request) async {
        final reply = request.response;
        await request.drain<void>();
        switch (request.uri.pathSegments.last) {
          case 'redirect':
            reply.redirect(
              Uri.parse('http://127.0.0.1:${server.port}/unexpected'),
            );
            return;
          case 'unexpected':
            unexpected++;
          case 'job':
            switch (request.method) {
              case 'PUT':
                dispatches++;
              case 'GET':
                if (dispatches == 0) {
                  reply.statusCode = 404;
                } else {
                  reply.write(
                    cancelled ? '{"state":"cancelled"}' : '{"state":"bad"}',
                  );
                }
              case 'DELETE':
                cancelled = true;
            }
        }
        await reply.close();
      });
      final http = HttpAgentAdapter(
        endpoint: Uri.parse('http://127.0.0.1:${server.port}/jobs'),
      );
      expect(
        () => HttpAgentAdapter(endpoint: Uri.parse('http://example.com/jobs')),
        throwsArgumentError,
      );
      await expectLater(
        http.dispatch(request(key: 'redirect')),
        throwsA(isA<HttpException>()),
      );
      expect(unexpected, 0);
      expect(await http.recover('job'), isNull);
      final receipt = await http.dispatch(request(key: 'job'));
      expect((await http.recover('job'))?.id, receipt.id);
      await expectLater(http.poll(receipt), throwsFormatException);
      await expectLater(
        http.sendMessage(receipt, 'message'),
        throwsUnsupportedError,
      );
      await http.cancel('job', receipt);
      expect((await http.poll(receipt)).state, TaskState.cancelled);
    },
  );

  final live = Platform.environment;
  for (final (name, variable) in [
    ('Harness bootstrap', 'PHASE2C_HARNESS'),
    ('Codex exec', 'PHASE2C_CODEX'),
    ('Codex ACP', 'PHASE2C_ACP'),
  ]) {
    test(
      '$name completes a benign coding task through TaskWatcher',
      () async {
        File(
          '${workspace.path}/add.dart',
        ).writeAsStringSync('int add(int a, int b) => a + b;\n');
        final store = Directory('${root.path}/harness-sessions');
        final binary = live[variable]!;
        final ExternalAgentAdapter adapter = switch (variable) {
          'PHASE2C_HARNESS' => CliAgentAdapter(
            directory: Directory('${root.path}/cli'),
            executable: binary,
            protocol: ExternalCliProtocol.harness,
            arguments: ['--model', 'scripted:test', '--store', store.path],
          ),
          'PHASE2C_CODEX' => CliAgentAdapter(
            directory: Directory('${root.path}/cli'),
            executable: binary,
            protocol: ExternalCliProtocol.codex,
          ),
          _ => AcpAgentAdapter(
            directory: Directory('${root.path}/acp'),
            executable: binary,
            handshakeTimeout: const Duration(seconds: 30),
          ),
        };
        final watcher = TaskWatcher(Directory('${root.path}/watch'), {
          'live': adapter,
        });
        addTearDown(watcher.close);
        final approved = <String>{};
        final terminal = watcher.wakeups.firstWhere(
          (w) => w.reason == TaskWakeReason.terminal,
        );
        final listener = watcher.wakeups.listen((wake) {
          if (wake.observation.state != TaskState.waitingApproval) return;
          final items = wake.observation.data['approvals'] as List;
          for (final item in items.cast<Json>()) {
            final id = item['requestId'] as String;
            if (!approved.add(id)) continue;
            final allowed = (item['options'] as List)
                .cast<Json>()
                .where((option) => option['kind'] == 'allow_once')
                .firstOrNull;
            final tool = item['toolCall'] as Json;
            // This run may approve a read of the disposable fixture only.
            final raw = jsonEncode(tool);
            final readFixture =
                tool['kind'] == 'read' && raw.contains('add.dart');
            unawaited(
              watcher.answerApproval(
                wake.taskId,
                id,
                readFixture ? (allowed?['optionId'] as String?) : null,
              ),
            );
          }
        });
        addTearDown(listener.cancel);
        watcher.start();
        final id = watcher.dispatch(
          target: 'live',
          parent: 'acceptance',
          idempotencyKey: variable,
          prompt: variable == 'PHASE2C_HARNESS'
              ? 'read add.dart'
              : 'For this Dart snippet: int add(int a, int b) => a + b; '
                    'reply with exactly the value of add(2, 3). No tools are needed.',
          workspace: workspace.path,
          options: WatchOptions(
            interval: const Duration(milliseconds: 80),
            maxInterval: const Duration(milliseconds: 250),
            deadline: DateTime.now().add(const Duration(seconds: 75)),
          ),
        );
        final result = await terminal.timeout(const Duration(seconds: 80));
        expect(
          result.observation.state,
          TaskState.succeeded,
          reason: '${result.observation.toJson()}',
        );
        final answer = result.observation.data['answer'] as String;
        expect(
          answer,
          variable == 'PHASE2C_HARNESS'
              ? contains('a + b')
              : matches(r'^\s*5\s*$'),
        );
        expect(result.observation.data['sessionId'], isA<String>());
        expect(watcher.activeTaskIds, isEmpty);
        expect(watcher.status(id)!['watch']['active'], false);
        print(
          '$name: succeeded, session recorded, answer=${answer.trim()}, '
          'active memory=0 disk=false',
        );
      },
      skip: live[variable] == null
          ? 'Set $variable to its executable path'
          : null,
      timeout: const Timeout(Duration(seconds: 90)),
    );
  }
}
