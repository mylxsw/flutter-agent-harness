import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/http_transport.dart';
import 'package:flutter_agent_harness/local_capabilities.dart';
import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/policy.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/sandbox.dart';
import 'package:path/path.dart' as p;

import 'catalog.dart';
import 'config.dart';
import 'controller.dart';
import 'exec_command.dart';
import 'host.dart';
import 'mcp_command.dart';
import 'paths.dart';
import 'workspace_capabilities.dart';

enum _Status { ok, warning, error, skipped }

typedef _Check = ({String id, _Status status, String message});

_Check _check(String id, _Status status, String message) =>
    (id: id, status: status, message: message);

int _report(Terminal terminal, bool json, List<_Check> checks) {
  final status = checks.any((check) => check.status == _Status.error)
      ? _Status.error
      : checks.any((check) => check.status == _Status.warning)
      ? _Status.warning
      : _Status.ok;
  final code = switch (status) {
    _Status.error => 2,
    _Status.warning => 1,
    _ => 0,
  };
  if (json) {
    terminal.write(
      '${jsonEncode({
        'status': status.name,
        'exitCode': code,
        'checks': [
          for (final check in checks) {'id': check.id, 'status': check.status.name, 'message': check.message},
        ],
      })}\n',
    );
  } else {
    for (final check in checks) {
      terminal.write(
        '${check.status.name.toUpperCase().padRight(7)} ${check.id}  ${check.message}\n',
      );
    }
  }
  return code;
}

int doctorArgumentError(Terminal terminal, bool json) =>
    _report(terminal, json, [
      _check(
        'arguments',
        _Status.error,
        'Usage: harness doctor [--json] [--workspace DIR] [--config FILE] '
            '[--store DIR] [--model MODEL | --profile ALIAS]',
      ),
    ]);

Future<int> runDoctor(
  HarnessHost host,
  Map<String, String> flags,
  List<String> words, {
  required bool hasImages,
}) async {
  final json = flags.containsKey('--json');
  if (words.length != 1 ||
      hasImages ||
      flags.keys.any(
        (key) => !const {
          '--json',
          '--config',
          '--store',
          '--workspace',
          '--model',
          '--profile',
        }.contains(key),
      ) ||
      flags.containsKey('--model') && flags.containsKey('--profile')) {
    return doctorArgumentError(host.terminal, json);
  }

  final paths = UserPaths(host.os, host.cwd.path, host.environment, flags);
  Settings? settings;
  Directory? workspace;
  final checks = <_Check>[];
  try {
    final file = File(paths.config);
    final type = FileSystemEntity.typeSync(file.path, followLinks: false);
    if (type != FileSystemEntityType.notFound && !file.existsSync()) {
      throw const FormatException();
    }
    _probeDirectory(file.parent);
    checks.add(
      _check(
        'configDirectory',
        _Status.ok,
        'Configuration directory is writable.',
      ),
    );
  } catch (_) {
    checks.add(
      _check(
        'configDirectory',
        _Status.error,
        'Configuration path is invalid or its directory is unwritable. Check --config.',
      ),
    );
  }
  try {
    settings = Settings(host, flags);
    checks.add(
      _check(
        'configuration',
        _Status.ok,
        settings.file.existsSync()
            ? 'Configuration file is readable and valid.'
            : 'No configuration file yet.',
      ),
    );
  } catch (_) {
    checks.add(
      _check(
        'configuration',
        _Status.error,
        'Cannot load configuration. Check its syntax, schema and file permissions.',
      ),
    );
  }
  try {
    _probeDirectory(settings?.store ?? Directory(paths.store()));
    checks.add(_check('storage', _Status.ok, 'Session store is writable.'));
  } catch (_) {
    checks.add(
      _check(
        'storage',
        _Status.error,
        'Session store is invalid or unwritable. Check --store.',
      ),
    );
  }
  try {
    workspace = settings == null
        ? Directory(
            Directory(
              paths.absolute(flags['--workspace'] ?? host.cwd.path),
            ).resolveSymbolicLinksSync(),
          )
        : commandWorkspace(settings);
    if (!workspace.existsSync()) throw const FormatException();
    checks.add(_check('workspace', _Status.ok, 'Workspace is accessible.'));
  } catch (_) {
    workspace = null;
    checks.add(
      _check(
        'workspace',
        _Status.error,
        'Check --workspace and ensure the session store is outside it.',
      ),
    );
  }

  final sandbox = _sandbox(workspace, settings);
  final model = _model(settings);
  final utilities = await Future.wait([
    _utility(host, 'rg', 'Dart search fallback will be used.'),
    _utility(host, 'git', 'Git-aware workspace features may be unavailable.'),
  ]);
  final (modelCheck, permissionMode) = await model;
  return _report(host.terminal, json, [
    ...checks,
    sandbox,
    ...utilities,
    modelCheck,
    ...await _mcp(settings, workspace, permissionMode),
    _check('daemon', _Status.skipped, 'Reserved for Phase 2.'),
  ]);
}

/// Check an existing directory or the parent under which it would be created.
/// A file, dangling link, or inaccessible path along that prefix is an error.
void _probeDirectory(Directory directory) {
  var ancestor = directory.absolute;
  while (!ancestor.existsSync()) {
    if (FileSystemEntity.typeSync(ancestor.path, followLinks: false) !=
            FileSystemEntityType.notFound ||
        p.equals(ancestor.path, ancestor.parent.path)) {
      throw const FormatException();
    }
    ancestor = ancestor.parent;
  }
  final scratch = ancestor.createTempSync('.harness-doctor-');
  try {
    File(p.join(scratch.path, 'write')).writeAsStringSync('doctor');
  } finally {
    scratch.deleteSync(recursive: true);
  }
}

_Check _sandbox(Directory? workspace, Settings? settings) {
  if (workspace == null) {
    return _check('sandbox', _Status.skipped, 'Workspace is unavailable.');
  }
  final result = SandboxVerification.detect(
    SandboxPolicy(
      workspace.path,
      enabled: settings?.sandboxEnabled ?? true,
      privatePaths: [
        if (settings != null) ...[settings.file.path, settings.store.path],
      ],
    ),
  );
  if (result.verified) {
    return _check(
      'sandbox',
      _Status.ok,
      '${result.backend.mechanism} self-test passed.',
    );
  }
  if (!result.policy.enabled) {
    return _check('sandbox', _Status.skipped, 'OS sandbox disabled.');
  }
  final expected = Platform.isMacOS
      ? 'Seatbelt'
      : Platform.isLinux
      ? 'bubblewrap (bwrap)'
      : 'OS sandbox';
  return _check(
    'sandbox',
    _Status.warning,
    '$expected ${result.failure == 'probeFailed' ? 'self-test failed' : 'unavailable'}. '
        'Harness continues without the OS sandbox.',
  );
}

Future<_Check> _utility(HarnessHost host, String name, String fallback) async {
  final windows = host.os == 'windows';
  final path = host.environment['PATH'] ?? '';
  final paths = p.Context(style: windows ? p.Style.windows : p.Style.posix);
  for (final directory in path.split(windows ? ';' : ':')) {
    if (!paths.isAbsolute(directory)) continue;
    final executable = paths.join(directory, windows ? '$name.exe' : name);
    Process? process;
    StreamSubscription<List<int>>? output, errors;
    try {
      process = await Process.start(
        executable,
        ['--version'],
        workingDirectory: Directory.systemTemp.path,
        includeParentEnvironment: false,
        environment: {
          'PATH': path,
          if (windows)
            if (host.environment['SystemRoot'] case final String root)
              'SystemRoot': root,
        },
      );
      output = process.stdout.listen((_) {});
      errors = process.stderr.listen((_) {});
      if (await process.exitCode.timeout(const Duration(seconds: 3)) == 0) {
        return _check(name, _Status.ok, '$name is on PATH and starts.');
      }
      break;
    } on ProcessException {
      continue;
    } on TimeoutException {
      process?.kill(ProcessSignal.sigkill);
      break;
    } finally {
      await output?.cancel();
      await errors?.cancel();
    }
  }
  return _check(
    name,
    _Status.warning,
    '$name failed its PATH check. $fallback',
  );
}

Future<(_Check, String?)> _model(Settings? settings) async {
  if (settings == null) {
    return (
      _check('model', _Status.skipped, 'Configuration could not be loaded.'),
      null,
    );
  }
  final spec = configuredModelSpec(settings);
  if (spec == null) {
    return (
      _check(
        'model',
        _Status.error,
        'No model selected. Run harness init or pass --model.',
      ),
      null,
    );
  }
  final catalog = Catalog(settings);
  final Json profile;
  final String permissionMode;
  try {
    profile = resolveModelSelection(settings, catalog, spec);
    permissionMode = parsePermissionMode(profile['permissionMode']);
  } catch (_) {
    return (
      _check(
        'model',
        _Status.error,
        'Model selection is invalid. Check the model or profile name.',
      ),
      null,
    );
  }
  return (await _probeModel(catalog, profile), permissionMode);
}

Future<_Check> _probeModel(Catalog catalog, Json profile) async {
  final cancellation = Cancellation();
  try {
    if (profile['provider'] == 'scripted') {
      return _check(
        'model',
        _Status.warning,
        'Offline model selected. Live connectivity was skipped.',
      );
    }
    if (catalog.keyFor(profile) == null) {
      return _check(
        'model',
        _Status.error,
        'Selected connection is missing its API key.',
      );
    }
    // Use the real selected endpoint and wire mode. Keep the probe independent
    // of local instructions, repository content and tool execution.
    final client = catalog.build(
      profile
        ..remove('instructionsFile')
        ..['maxOutputTokens'] = 32,
    );
    if (client is WireClient) client.thinkingBudget = null;
    var complete = false;
    await client
        .stream(
          [
            {'role': 'user', 'text': 'Reply with OK.'},
          ],
          const {},
          cancellation,
        )
        .forEach((delta) {
          if (delta is AttemptCompleted) complete = true;
        })
        .timeout(const Duration(seconds: 15));
    if (complete) {
      return _check(
        'model',
        _Status.ok,
        'Selected model completed a minimal request.',
      );
    }
  } on TimeoutException {
    return _check('model', _Status.error, 'Model request timed out.');
  } on ModelError catch (error) {
    final status = error.httpStatus;
    if (status != null) {
      return _check(
        'model',
        _Status.error,
        'Model request failed (HTTP $status).',
      );
    }
  } catch (_) {
    // Config values, exceptions and provider output may contain credentials.
  } finally {
    cancellation.cancel();
  }
  return _check(
    'model',
    _Status.error,
    'Model check failed. Verify the model selection, endpoint and credentials.',
  );
}

Future<List<_Check>> _mcp(
  Settings? settings,
  Directory? workspace,
  String? permissionMode,
) async {
  if (settings == null || workspace == null) {
    return [
      _check(
        'mcp',
        _Status.skipped,
        'Configuration or workspace is unavailable.',
      ),
    ];
  }
  final checks = <_Check>[];
  try {
    final project = projectMcpServers(workspace.path);
    final scope = workspaceCapabilities(settings.data, workspace.path);
    final effective = scope['mcp'] as Json;
    final trust = scope['mcpTrust'];
    if (trust != null && trust is! Json) throw const FormatException();
    if (project.isEmpty && effective.isEmpty) {
      return [_check('mcp', _Status.skipped, 'No MCP servers are configured.')];
    }
    privateMcpFile(settings, workspace.path);
    final sources = workspaceLocalCapabilities(settings, workspace.path);
    try {
      final names = {...project.keys, ...effective.keys}.toList()..sort();
      // Refer to servers by position in the sorted list, never by names,
      // commands, URLs or errors supplied by a configuration or a server.
      final validName = RegExp(r'^[a-z0-9][a-z0-9_-]{0,47}$');
      for (final (index, name) in names.indexed) {
        final id = 'mcp.${index + 1}';
        if (!validName.hasMatch(name)) {
          checks.add(_check(id, _Status.error, 'Invalid MCP server name.'));
          continue;
        }
        if (project.containsKey(name)) {
          final entry = project[name];
          if (!validMcpSource(entry)) {
            checks.add(
              _check(
                '$id.project',
                _Status.error,
                'Invalid project MCP configuration.',
              ),
            );
          } else if (trust?[name] != mcpFingerprint(name, entry)) {
            checks.add(
              _check(
                '$id.project',
                _Status.warning,
                'Project MCP server needs trust. See harness mcp list.',
              ),
            );
          }
        }
        if (!effective.containsKey(name)) continue;
        if (!validMcpSource(effective[name])) {
          checks.add(
            _check(id, _Status.error, 'Invalid active MCP configuration.'),
          );
          continue;
        }
        if (permissionMode == null) {
          checks.add(
            _check(
              id,
              _Status.warning,
              'Discovery is pending until the model permission mode can be resolved.',
            ),
          );
          continue;
        }
        try {
          final count = await probeMcp(
            settings,
            workspace.path,
            name,
            sources,
            permissionMode: permissionMode,
          );
          checks.add(
            count == null
                ? _check(
                    id,
                    _Status.warning,
                    'Discovery requires approval. Run harness mcp test NAME for this server.',
                  )
                : _check(
                    id,
                    _Status.ok,
                    'MCP discovery succeeded ($count tools).',
                  ),
          );
        } on ToolFailure catch (error) {
          if (error.reason == 'mcpSourceDenied') {
            checks.add(
              _check(id, _Status.error, 'MCP discovery is blocked by policy.'),
            );
          } else {
            checks.add(_mcpFailure(id));
          }
        } catch (_) {
          checks.add(_mcpFailure(id));
        }
      }
    } finally {
      await sources.close();
    }
  } catch (_) {
    checks.add(
      _check(
        'mcp',
        _Status.error,
        'Cannot load trusted MCP configuration. Check harness mcp list.',
      ),
    );
  }
  return checks;
}

_Check _mcpFailure(String id) => _check(
  id,
  _Status.error,
  'MCP discovery failed. Check launch settings, credentials and policy.',
);
