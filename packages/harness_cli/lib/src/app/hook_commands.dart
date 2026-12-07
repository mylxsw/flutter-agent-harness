import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_agent_harness/command.dart';
import 'package:flutter_agent_harness/credential_redaction.dart';
import 'package:flutter_agent_harness/hooks.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/sandbox.dart';
import 'package:flutter_agent_harness/workspace.dart';
import 'package:path/path.dart' as p;

import 'config.dart';
import 'workspace_info.dart';

enum _HookEvent { PreToolUse, PostToolUse, Stop, Notification }

typedef _Command = ({
  String executable,
  List<String> args,
  String matcher,
  int timeoutMs,
});

typedef _HookConfig = Map<_HookEvent, List<_Command>>;

_HookConfig _parseHooks(Object? value) {
  if (value == null) return {};
  const invalid = FormatException('Invalid command hook configuration.');
  if (value is! Json) throw invalid;
  final result = <_HookEvent, List<_Command>>{};
  for (final entry in value.entries) {
    final event = _HookEvent.values
        .where((e) => e.name == entry.key)
        .firstOrNull;
    if (event == null || entry.value is! List) throw invalid;
    final commands = result[event] = [];
    for (final command in entry.value as List) {
      if (command is! Json) throw invalid;
      final executable = command['command'];
      final args = command['args'] ?? [];
      final matcher = command['matcher'] ?? '*';
      final timeout = command['timeoutMs'] ?? 5000;
      if (executable is! String ||
          executable.trim().isEmpty ||
          executable.contains('\x00') ||
          args is! List ||
          args.any((a) => a is! String || a.contains('\x00')) ||
          matcher is! String ||
          matcher.trim().isEmpty ||
          timeout is! int ||
          timeout < 1 ||
          timeout > 600000) {
        throw invalid;
      }
      commands.add((
        executable: executable,
        args: args.cast<String>(),
        matcher: matcher,
        timeoutMs: timeout,
      ));
    }
  }
  return result;
}

List<int>? _projectHookBytes(Directory workspace) {
  final directory = p.join(workspace.path, '.harness');
  final file = p.join(directory, 'hooks.json');
  if (FileSystemEntity.typeSync(directory, followLinks: false) !=
          FileSystemEntityType.directory ||
      FileSystemEntity.typeSync(file, followLinks: false) !=
          FileSystemEntityType.file) {
    return null;
  }
  final reader = File(file).openSync();
  try {
    final bytes = reader.readSync(256 * 1024 + 1);
    if (bytes.length > 256 * 1024) {
      throw const FormatException(
        'Project hook configuration exceeds 256 KiB.',
      );
    }
    return bytes;
  } finally {
    reader.closeSync();
  }
}

_HookConfig _parseProject(List<int> bytes) {
  final document = jsonDecode(utf8.decode(bytes));
  if (document is! Json ||
      document['schemaVersion'] != null && document['schemaVersion'] != 1) {
    throw const FormatException('Expected project hook schema version 1.');
  }
  return _parseHooks(
    document['hooks'] ??
        {
          for (final entry in document.entries)
            if (entry.key != 'schemaVersion') entry.key: entry.value,
        },
  );
}

bool _privateTrust(Settings config, Directory workspace) {
  if (FileSystemEntity.typeSync(config.file.path, followLinks: false) ==
      FileSystemEntityType.link) {
    return false;
  }
  final path = canonicalStorePath(Directory(config.file.path));
  return !p.equals(workspace.path, path) && !p.isWithin(workspace.path, path);
}

String? _trustedFingerprint(Settings config, Directory workspace) {
  final trust = config.data['hookTrust'];
  return trust is Json &&
          trust[workspace.path] is String &&
          _privateTrust(config, workspace)
      ? trust[workspace.path] as String
      : null;
}

void manageHooks(Settings config, Directory workspace, List<String> args) {
  final terminal = config.host.terminal;
  final bytes = _projectHookBytes(workspace);
  final fingerprint = bytes == null ? null : sha256.convert(bytes).toString();
  switch (args) {
    case [] || ['list']:
      if (bytes == null) {
        terminal.write('No project hooks configured.\n');
        return;
      }
      final trust = _trustedFingerprint(config, workspace) == fingerprint
          ? 'trusted'
          : 'requires trust';
      terminal.write('Project hooks: $trust ($fingerprint)\n');
      for (final entry in _parseProject(bytes).entries) {
        for (final command in entry.value) {
          terminal.write(
            '${config.redact(jsonEncode({'event': entry.key.name, 'command': command.executable, 'args': command.args, 'matcher': command.matcher, 'timeoutMs': command.timeoutMs}))}\n',
          );
        }
      }
    case ['trust', final expected]:
      if (bytes == null || expected != fingerprint) {
        throw const FormatException(
          'Project hook fingerprint changed or missing. Run harness hooks list.',
        );
      }
      _parseProject(bytes);
      if (!_privateTrust(config, workspace)) {
        throw const FormatException(
          'Store hook trust in a user config outside the workspace.',
        );
      }
      final trust = config.data['hookTrust'];
      config.data['hookTrust'] = {
        if (trust is Json) ...trust,
        workspace.path: expected,
      };
      config.save();
      terminal.write('Trusted project hooks for this workspace.\n');
    default:
      throw const FormatException(
        'Usage: harness hooks list | trust FINGERPRINT',
      );
  }
}

SessionHooks? configuredHooks({
  required Settings config,
  required Directory workspace,
  required SandboxVerification sandbox,
  required void Function(String) diagnostic,
  required String Function(String) redact,
  required bool Function(Object?) knownScalar,
}) {
  final private = _privateTrust(config, workspace);
  final global = private
      ? _parseHooks(config.data['hooks'])
      : <_HookEvent, List<_Command>>{};
  if (config.data['hooks'] != null && !private) {
    diagnostic('User hooks require a config outside the workspace.');
  }
  final fingerprint = _trustedFingerprint(config, workspace);
  var project = <_HookEvent, List<_Command>>{};
  try {
    final bytes = _projectHookBytes(workspace);
    if (bytes != null) {
      if (sha256.convert(bytes).toString() == fingerprint) {
        project = _parseProject(bytes);
      } else {
        diagnostic('Project hooks require trust. Run harness hooks list.');
      }
    }
  } on Exception {
    diagnostic('Could not load project hooks.');
  }
  if (global.isEmpty && project.isEmpty) return null;

  final environment = <String, String>{
    for (final entry in config.host.environment.entries)
      if (const {
            'PATH',
            'SYSTEMROOT',
            'WINDIR',
            'LANG',
          }.contains(entry.key.toUpperCase()) &&
          redact(entry.value) == entry.value)
        entry.key: entry.value,
    'DART_SUPPRESS_ANALYTICS': 'true',
  };

  Future<HookDecision> invoke(
    _HookEvent kind,
    Json event,
    Cancellation cancellation,
  ) async {
    var current = event;
    Json? replacement;
    Future<HookDecision> run(_Command command) async {
      final label = kind.name;
      try {
        if (!sandbox.verified &&
            sandbox.policy.mode != SandboxMode.dangerFullAccess) {
          throw const FormatException('OS sandbox is unavailable.');
        }
        final executable = _resolveExecutable(
          command.executable,
          workspace,
          environment,
        );
        final data = {
          'hookEvent': label,
          for (final key in [
            'sessionId',
            'runId',
            'status',
            'reason',
            'name',
            'toolCallId',
            'arguments',
          ])
            if (current.containsKey(key)) key: current[key],
          if (current['result'] case final Json result)
            'result': {
              for (final key in [
                'status',
                'reason',
                'exitCode',
                'durationMs',
                'stdoutBytes',
                'stderrBytes',
              ])
                if (result.containsKey(key)) key: result[key],
            },
        };
        // Correlation IDs are generated by the runtime and carry no credentials.
        final payload =
            redactCredentialPayload(
                  {...data, 'sessionId': null},
                  known: (value) => redact(value) != value,
                  knownScalar: knownScalar,
                )
                as Json;
        payload['sessionId'] = current['sessionId'];
        final output = await runHookProcess(
          sandbox,
          executable,
          command.args,
          environment,
          '${jsonEncode(payload)}\n',
          command.timeoutMs,
          cancellation,
        );
        if (cancellation.cancelled) return const HookDecision.deny();
        if (output['status'] == 'timedOut') {
          throw const FormatException('Command timed out.');
        }
        if (output['status'] != 'ok' || output['exitCode'] != 0) {
          throw const FormatException('Command failed.');
        }
        final guard = kind == _HookEvent.PreToolUse;
        if (output['stdoutTruncated'] == true) {
          if (!guard) return const HookDecision.allow();
          throw const FormatException('Response exceeds 16 KiB.');
        }
        final text = (output['stdout'] as String).trim();
        if (text.isEmpty) return const HookDecision.allow();
        final Object? reply;
        try {
          reply = jsonDecode(text);
        } on FormatException {
          if (!guard) return const HookDecision.allow();
          rethrow;
        }
        if (!guard && reply is! Json) return const HookDecision.allow();
        if (reply is! Json ||
            (reply['message'] != null && reply['message'] is! String) ||
            (reply['reason'] != null && reply['reason'] is! String)) {
          throw const FormatException('Invalid response.');
        }
        if (reply['message'] case final String message) {
          diagnostic('$label: ${_safeMessage(message, redact)}');
        }
        return switch (reply['decision']) {
          null || 'allow' => const HookDecision.allow(),
          'deny' => HookDecision.deny(
            _safeMessage(
              reply['reason'] as String? ?? 'Denied by hook.',
              redact,
            ),
          ),
          'modify'
              when reply['arguments'] is Json &&
                  kind == _HookEvent.PreToolUse =>
            HookDecision.modify(reply['arguments'] as Json),
          _ => throw const FormatException('Invalid decision.'),
        };
      } on Exception catch (e) {
        final message = e is FormatException && e.source == null
            ? e.message
            : 'Could not run hook or decode its response.';
        return HookDecision.deny('$label failed: $message');
      }
    }

    for (final (commands, isProject) in [
      (global[kind] ?? const <_Command>[], false),
      (project[kind] ?? const <_Command>[], true),
    ]) {
      for (final command in commands) {
        if (cancellation.cancelled) return const HookDecision.deny();
        if (command.matcher != '*' &&
            !command.matcher.split('|').contains(current['name'])) {
          continue;
        }
        if (isProject) {
          try {
            final bytes = _projectHookBytes(workspace);
            if (bytes == null ||
                sha256.convert(bytes).toString() != fingerprint) {
              diagnostic(
                'Project hooks changed. Run harness hooks list to review trust.',
              );
              break;
            }
          } on Exception {
            diagnostic('Could not verify project hooks.');
            break;
          }
        }
        final decision = await run(command);
        if (decision.action == HookAction.deny) {
          if (kind == _HookEvent.PreToolUse) return decision;
          if (decision.reason != null)
            diagnostic('${kind.name}: ${decision.reason}');
        } else if (decision.arguments case final args?) {
          replacement = args;
          current = {...current, 'arguments': args};
        }
      }
    }
    return replacement == null
        ? const HookDecision.allow()
        : HookDecision.modify(replacement);
  }

  Future<void> observeTerminal(
    _HookEvent kind,
    Json event,
    Cancellation turn,
  ) async {
    if (event['status'] != 'cancelled' &&
        (!turn.cancelled || event['status'] == 'running')) {
      await invoke(kind, event, turn);
      return;
    }
    // Active tools and hooks stop on the turn token. Terminal observers get a
    // short, independent window to deliver the committed outcome.
    final cleanup = Cancellation();
    final deadline = Timer(const Duration(seconds: 1), cleanup.cancel);
    try {
      await invoke(kind, event, cleanup);
    } finally {
      deadline.cancel();
    }
  }

  bool has(_HookEvent event) =>
      (global[event]?.isNotEmpty ?? false) ||
      (project[event]?.isNotEmpty ?? false);
  return SessionHooks(
    beforeToolCall: has(_HookEvent.PreToolUse)
        ? (event, cancel) => invoke(_HookEvent.PreToolUse, event, cancel)
        : null,
    afterToolCall: has(_HookEvent.PostToolUse)
        ? (event, cancel) async => invoke(_HookEvent.PostToolUse, event, cancel)
        : null,
    onTurnFinished: has(_HookEvent.Stop)
        ? (event, cancel) => observeTerminal(_HookEvent.Stop, event, cancel)
        : null,
    onTaskStateChanged: has(_HookEvent.Notification)
        ? (event, cancel) =>
              observeTerminal(_HookEvent.Notification, event, cancel)
        : null,
  );
}

String _safeMessage(String message, String Function(String) redact) =>
    isCredentialText(message) ? redactedCredential : redact(message);

String _resolveExecutable(
  String executable,
  Directory workspace,
  Map<String, String> environment,
) {
  if (p.isAbsolute(executable)) return executable;
  if (executable.contains('/') || executable.contains('\\')) {
    return Workspace(workspace).resolve(executable);
  }
  final path = environment.entries
      .where((entry) => entry.key.toUpperCase() == 'PATH')
      .firstOrNull
      ?.value;
  for (final directory in (path ?? '').split(Platform.isWindows ? ';' : ':')) {
    if (!p.isAbsolute(directory)) continue;
    for (final suffix in ['', if (Platform.isWindows) '.exe']) {
      final file = File(p.join(directory, executable + suffix));
      if (file.existsSync()) return file.resolveSymbolicLinksSync();
    }
  }
  throw const FormatException('Hook executable not found.');
}
