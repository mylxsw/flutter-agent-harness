import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/durable.dart';
import 'package:flutter_agent_harness/memory.dart';
import 'package:flutter_agent_harness/policy_host.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:path/path.dart' as p;

import 'config.dart';
import 'host.dart';

Future<int> runMemoryCommand(Settings config, List<String> positional) async {
  final command = positional.length == 2 ? positional[1] : '';
  final options = switch (command) {
    'remember' || 'recall' || 'maintain' => <String>{},
    'correct' || 'forget' || 'replay' || 'derive' => {'--id', '--revision'},
    _ => throw const FormatException(
      'Expected memory remember, recall, correct, forget, replay, derive or maintain',
    ),
  };
  final flags = config.flags;
  if (command == 'maintain' && flags.containsKey('--request')) {
    throw const FormatException('Maintenance does not take a request ID');
  }
  if (flags.keys.any(
    (key) => !{
      '--store',
      '--workspace',
      '--config',
      '--session',
      '--tier',
      '--request',
      ...options,
    }.contains(key),
  )) {
    throw const FormatException('Unknown memory option');
  }
  String require(String name) =>
      flags[name] ?? (throw FormatException('Memory requires $name'));
  final sessionId = require('--session');
  final args = <String, dynamic>{
    if (options.isNotEmpty) ...{
      'id': require('--id'),
      'revision': int.tryParse(require('--revision')),
    },
  };
  final host = config.host;
  Input? input;
  try {
    final workspace = Directory(
      config.paths.absolute(flags['--workspace'] ?? host.cwd.path),
    );
    final sessions = SessionStore(config.store);
    final directory = sessions.resolveId(sessionId, canonicalOnly: true);
    final session = DurableSession(
      directory,
      store: sessions,
      suppliedWorkspace: workspace,
    );
    final state = session.transcript;
    final files = session.files(state);
    final memory = MemoryStore(
      Directory(p.join(config.store.path, 'memory-v1')),
    ).session(sessions, workspace, sessionId);
    final base = createPolicy(
      PolicyOptions(tier: flags['--tier'] ?? config.defaultTier),
      files,
      config.store,
      directory,
      state.events,
      (_) {},
    );
    final policy = MemoryPolicy(memory, base);
    if (command == 'maintain') {
      await memory.maintenance().compact();
      host.terminal.write('{"status":"ok"}\n');
      return 0;
    }
    final reader = input = Input.of(host.terminal);
    return await reader.session(() async {
      if (['remember', 'recall', 'correct', 'derive'].contains(command)) {
        final field = command == 'recall' ? 'query' : 'text';
        host.terminal.writeError('Enter memory $field on one line.\n');
        final value = await reader.read(mask: true);
        if (value == null || value != config.redact(value)) {
          throw ToolFailure('invalidMemoryArguments');
        }
        args[field] = value;
      }
      final result = await memory.invoke(
        'memory_$command',
        args,
        policy: policy,
        operation: flags['--request'] ?? newId(),
        approve: (_) async {
          host.terminal.writeError('Approve memory $command once? [y/N]\n');
          return (await reader.read())?.trim().toLowerCase() == 'y';
        },
      );
      host.terminal.write('${jsonEncode(result)}\n');
      return 0;
    });
  } on ToolFailure {
    rethrow;
  } on Object {
    throw ToolFailure('memoryCommandFailed');
  } finally {
    await input?.subscription.cancel();
  }
}
