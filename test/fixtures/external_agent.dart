import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/adapters/cli.dart';
import 'package:flutter_agent_harness/external_agent.dart';
import 'package:flutter_agent_harness/watcher.dart';

Future<void> main(List<String> args) async {
  void emit(Map<String, dynamic> value) => stdout.writeln(jsonEncode(value));

  final [_, root, executable, work, mode] = args;
  final agent = CliAgentAdapter(
    directory: Directory('$root/cli'),
    executable: executable,
    protocol: ExternalCliProtocol.harness,
  );
  final watcher = TaskWatcher(Directory('$root/watch'), {
    'cli': mode == 'initial' ? _LostReply(agent) : agent,
  });
  final terminal = watcher.wakeups.firstWhere(
    (w) => w.reason == TaskWakeReason.terminal,
  );
  watcher.start();
  final id = watcher.dispatch(
    target: 'cli',
    parent: 'parent',
    idempotencyKey: 'restart',
    prompt: 'restored',
    workspace: work,
    options: WatchOptions(
      interval: const Duration(milliseconds: 40),
      maxInterval: const Duration(milliseconds: 100),
    ),
  );
  emit({'id': id});
  if (mode == 'initial') {
    await stdout.flush();
    await stdin.drain<void>();
  } else {
    final wake = await terminal;
    emit({
      'parent': wake.parent,
      ...wake.observation.toJson(),
      'inMemory': watcher.activeTaskIds.contains(id),
      'onDisk': watcher.status(id)!['watch']['active'],
    });
    watcher.acknowledge(wake.id);
    watcher.close();
  }
}

// Leave the accepted job running without returning its receipt to the watcher.
final class _LostReply extends ExternalAgentAdapter {
  _LostReply(this.adapter);
  final CliAgentAdapter adapter;

  @override
  ExternalAgentCapabilities get capabilities => adapter.capabilities;

  @override
  Future<ExternalReceipt> dispatch(ExternalDispatch request) async {
    await adapter.dispatch(request);
    return Completer<ExternalReceipt>().future;
  }

  @override
  Future<ExternalReceipt?> recover(String key) => adapter.recover(key);

  @override
  Future<ExternalObservation> poll(ExternalReceipt receipt) =>
      adapter.poll(receipt);

  @override
  Future<void> cancel(String key, ExternalReceipt? receipt) =>
      adapter.cancel(key, receipt);
}
