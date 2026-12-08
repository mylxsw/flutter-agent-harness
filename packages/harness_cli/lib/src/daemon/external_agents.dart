import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/adapters/acp.dart';
import 'package:flutter_agent_harness/adapters/cli.dart';
import 'package:flutter_agent_harness/adapters/http.dart';
import 'package:flutter_agent_harness/adapters/storage.dart';
import 'package:flutter_agent_harness/external_agent.dart';
import 'package:flutter_agent_harness/runtime.dart' show Json;
import 'package:flutter_agent_harness/watcher.dart';
import 'package:path/path.dart' as p;

/// Installed by the daemon operator in the private store outside the project.
/// Only entries in this file can be selected by a task tool.
TaskWatcher? daemonExternalWatches(
  String store,
  Map<String, String> environment,
) {
  if (Platform.isWindows) return null;
  final config = File(p.join(store, 'external-agents.json'));
  final data = Directory(p.join(store, 'external-agents'));
  if (!config.existsSync() && !data.existsSync()) return null;
  final entries = config.existsSync()
      ? jsonDecode(config.readAsStringSync()) as Json
      : const <String, dynamic>{};
  final directory = privateDirectory(data);
  final agents = <String, ExternalAgentAdapter>{};
  final workspaces = <String, String>{};
  final secrets = <String>{};
  for (final MapEntry(key: target, value: raw) in entries.entries) {
    if (!RegExp(r'^(cli|acp|mcp):[a-zA-Z0-9_-]+$').hasMatch(target)) {
      throw const FormatException('Invalid external agent target');
    }
    final row = raw as Json;
    final agentStore = Directory(p.join(directory.path, target));
    final kind = target.split(':').first;
    if (kind == 'mcp') {
      final headerVariables = (row['headerEnv'] as Json?) ?? const {};
      final headers = <String, String>{};
      for (final entry in headerVariables.entries) {
        final value = environment[entry.value as String];
        if (value == null || value.isEmpty) {
          throw const FormatException('Missing external HTTP credential');
        }
        secrets.add(value);
        headers[entry.key] = value;
      }
      agents[target] = HttpAgentAdapter(
        endpoint: Uri.parse(row['endpoint'] as String),
        messages: row['messages'] == true,
        headers: headers,
      );
      continue;
    }

    final executable = row['executable'] as String;
    final workspace = row['workspace'] as String;
    if (!p.isAbsolute(executable) || !p.isAbsolute(workspace)) {
      throw const FormatException(
        'External executable and workspace must be absolute',
      );
    }
    workspaces[target] = Directory(workspace).resolveSymbolicLinksSync();
    final args = (row['arguments'] as List? ?? const []).cast<String>();
    agents[target] = kind == 'acp'
        ? AcpAgentAdapter(
            directory: agentStore,
            executable: executable,
            arguments: args,
          )
        : CliAgentAdapter(
            directory: agentStore,
            executable: executable,
            arguments: args,
            protocol: ExternalCliProtocol.values.byName(
              row['protocol'] as String,
            ),
          );
  }
  return TaskWatcher(
    Directory(p.join(directory.path, 'watches')),
    agents,
    workspaces: workspaces,
    redact: (text) {
      for (final secret in secrets) {
        text = text.replaceAll(secret, '[redacted]');
      }
      return text;
    },
  );
}
