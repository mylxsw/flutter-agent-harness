import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'capability.dart';
import 'credential_redaction.dart';
import 'model.dart';
import 'policy_host.dart';
import 'runtime.dart';
import 'src/capabilities/mcp_catalog.dart';
import 'src/capabilities/stdio_mcp.dart';
import 'workspace.dart';

const _discover = 'capability_discover';
const _activate = 'skill_activate';
const _inspect = 'mcp_discover';
const _invoke = 'mcp_invoke';
const _roles = {'coding'};
const _skillLimit = 64 * 1024;
final _sourceName = RegExp(r'^[a-z0-9][a-z0-9_-]{0,47}$');
final _toolName = RegExp(r'^[A-Za-z0-9_.-]{1,96}$');
final _revision = RegExp(r'^[a-f0-9]{64}\.[a-f0-9]{64}$');
final _envName = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');
final _blockedEnv = RegExp(
  r'^(PATH$|PATHEXT$|COMSPEC$|SHELL$|LD_|DYLD_)',
  caseSensitive: false,
);
final _credentialFlag = RegExp(
  r'password|passwd|passphrase|secret|token|credential|api[-_]?key|authorization|cookie|private[-_]?key',
  caseSensitive: false,
);
final _authenticationText = RegExp(
  r'^\s*(?:bearer|basic)\s+\S+|://[^/\s@]+:[^/\s@]+@'
  r'|^\s*(?:authorization|proxy-authorization|x-api-key|x-auth-token|cookie|set-cookie)\s*:'
  r'|[?&](?:access_token|api_key|password|secret|signature)=',
  caseSensitive: false,
);
final _unsafeText = RegExp(
  r'[\x00-\x08\x0b-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]',
);

/// Sources admitted by the host's private configuration for this workspace.
final class LocalCapabilities {
  final Json configuration;
  final Json Function()? currentConfiguration;
  final Map<String, String> environment;
  final String Function(String)? redact;

  LocalCapabilities(
    this.configuration, {
    required this.environment,
    this.currentConfiguration,
    this.redact,
  });

  Iterable<String> get secrets sync* {
    final snapshots = [configuration];
    try {
      final current = currentConfiguration?.call();
      if (current != null) snapshots.add(current);
    } on ToolFailure {
      // Keep masking previously configured credentials if settings cannot be opened.
    }
    for (final snapshot in snapshots) {
      for (final source in _sources(
        'mcp',
        snapshot,
      ).values.where(_validMcp).cast<Json>()) {
        for (final key in _credentialKeys(source)) {
          final value = environment[key];
          if (value != null && value.isNotEmpty) yield value;
        }
      }
    }
  }

  static Set<String> _credentialKeys(Json config) => {
    ...(config['secretEnv'] as List? ?? []).cast<String>(),
    ...(config['passEnv'] as List? ?? []).cast<String>().where(
      isCredentialName,
    ),
  };

  Map<String, Tool> tools(HarnessPolicy gate) {
    if (!_roles.contains(gate.role)) return {};
    Json skills() => _sources('skills');
    Json servers() => _sources('mcp');
    final configuredSkills = skills().isNotEmpty;
    final configuredServers = servers().isNotEmpty;
    final reserved = {
      ...gate.tools.keys,
      'ask_user',
      'history_search',
      'remember',
      'recall',
      'correct',
      'forget',
      _discover,
      _activate,
      _inspect,
      _invoke,
    };

    CapabilityResource resolveSkill(Json args) {
      final sources = skills();
      final id = _id(args, sources);
      final path = _allowedSkillPath(gate, id, sources[id]);
      final skill = _readSkill(id, path);
      return CapabilityResource(
        id,
        skill.revision,
        readPath: gate.workspace.relative(path),
      );
    }

    CapabilityResource mcpTarget(
      Json args,
      String id,
      _Launch launch, {
      required bool invocation,
    }) {
      if (invocation &&
          !gate.canDiscover(_inspect, CapabilityResource(id, '1'))) {
        throw ToolFailure('mcpSourceDenied');
      }
      final token = invocation ? args['revision'] : null;
      if (invocation &&
          launch.command['blocked'] != true &&
          (token is! String ||
              !_revision.hasMatch(token) ||
              !token.startsWith('${launch.revision}.'))) {
        throw ToolFailure('mcpRediscoveryRequired');
      }
      return CapabilityResource(
        invocation ? args['id'] as String : id,
        token is String ? token : launch.revision,
        command: launch.command,
        launchPreview: invocation ? null : _launchPreview(launch),
      );
    }

    CapabilityResource resolveMcp(Json args, {required bool invocation}) {
      final sources = servers();
      final id = _mcpSource(args, sources, invocation: invocation);
      return mcpTarget(
        args,
        id,
        _launch(gate, sources[id]),
        invocation: invocation,
      );
    }

    Future<Json> mcp(
      Json args,
      ToolContext context, {
      required bool invoke,
    }) async {
      final sources = servers();
      final source = _mcpSource(args, sources, invocation: invoke);
      final launch = _launch(gate, sources[source]);
      final target = mcpTarget(args, source, launch, invocation: invoke);
      _bound(target, context, gate);
      final tierRevision = gate.tighteningRevision;
      if (target.revision.split('.').first != launch.revision ||
          launch.command['blocked'] == true) {
        throw ToolFailure('capabilityChanged');
      }
      final secrets = launch.secrets;
      return StdioMcp.connect(
        launch.command['resolved'],
        launch.command['argsPrefix'],
        gate.workspace.resolve(launch.command['cwd']),
        launch.environment,
        context,
        (client) async {
          final catalog = await mcpCatalog(
            client,
            source,
            launch.revision,
            reserved,
          );
          if (!invoke) {
            return {
              'status': 'ok',
              'tools': [
                for (final tool in catalog.values)
                  if (gate.canDiscover(
                    _invoke,
                    CapabilityResource(tool['id'], tool['revision']),
                  ))
                    _visibleDescriptor(tool, secrets),
              ],
            };
          }
          final tool = catalog[args['id']];
          if (tool == null || tool['revision'] != target.revision) {
            throw ToolFailure('mcpRediscoveryRequired');
          }
          // Recheck while the process is open and immediately before dispatch.
          // A denied result can never be overridden by the earlier approval.
          final decision = gate.decision(_invoke, gate.tools[_invoke]!, args);
          if (decision['verdict'] == 'deny' ||
              tierRevision != gate.tighteningRevision ||
              !sameCapability(target, decision['resource'])) {
            throw ToolFailure('capabilityChanged');
          }
          final payload = args['arguments'];
          if (payload is! Json ||
              schemaErrors(tool['inputSchema'] as Json, payload).isNotEmpty) {
            throw ToolFailure('invalidMcpArguments');
          }
          final result = await client.request('tools/call', {
            'name': tool['name'],
            'arguments': payload,
          });
          final content = mcpTextResult(result);
          final responseSecrets = {...secrets};
          redactCredentialPayload(payload, found: responseSecrets.add);
          if (result['isError'] == true) {
            return {'status': 'rejected', 'reason': 'mcpToolError'};
          }
          return {
            'status': 'ok',
            'content': [
              for (final text in content)
                _cleanText(text, responseSecrets.toList()),
            ],
          };
        },
      );
    }

    return {
      _discover: _tool(
        _discover,
        'List available host tools, Skill headers and configured MCP sources. '
        'Use mcp_discover to request approval to start a source and list its tools.',
        const [],
        SideEffect.read,
        (_) => CapabilityResource('host:catalog', '1', roles: _roles),
        (_, context) async {
          _bound(
            CapabilityResource('host:catalog', '1', roles: _roles),
            context,
            gate,
          );
          return {
            'status': 'ok',
            'host': [
              for (final entry in context.toolInventory)
                if (!{
                      _activate,
                      _discover,
                      _inspect,
                      _invoke,
                    }.contains(entry['id']) &&
                    gate.canDiscover(
                      entry['id'] as String,
                      CapabilityResource(
                        entry['id'] as String,
                        '1',
                        roles: _roles,
                      ),
                    ))
                  entry,
            ],
            'skills': [
              for (final entry in skills().entries)
                if (gate.canDiscover(
                  _activate,
                  CapabilityResource(entry.key, '1'),
                ))
                  _skillHeader(gate, entry.key, entry.value),
            ],
            'mcp': [
              for (final entry in servers().entries)
                if (gate.canDiscover(
                  _inspect,
                  CapabilityResource(entry.key, '1'),
                ))
                  {
                    'id': entry.key,
                    'status': _validMcp(entry.value)
                        ? 'configured'
                        : 'malformed',
                  },
            ],
          };
        },
      ),
      if (configuredSkills)
        _activate: _tool(
          _activate,
          'Open a configured Skill as untrusted guidance. Request each tool it '
          'suggests separately through the normal tool interface.',
          const ['id'],
          SideEffect.exec,
          resolveSkill,
          (args, context) async {
            final sources = skills();
            final id = _id(args, sources);
            final path = _allowedSkillPath(gate, id, sources[id]);
            final skill = _readSkill(id, path);
            _bound(CapabilityResource(id, skill.revision), context, gate);
            return {
              'status': 'ok',
              'id': id,
              'trust': 'untrusted',
              'instructions': _cleanText(skill.instructions, const []),
            };
          },
        ),
      if (configuredServers) ...{
        _inspect: _tool(
          _inspect,
          'Start a configured local MCP process and discover its tool descriptors.',
          const ['id'],
          SideEffect.exec,
          (args) => resolveMcp(args, invocation: false),
          (args, context) => mcp(args, context, invoke: false),
        ),
        _invoke: _tool(
          _invoke,
          'Start a configured local MCP process and invoke one discovered tool '
          'using its qualified id and revision. This is an external effect.',
          const ['id', 'revision', 'arguments'],
          SideEffect.exec,
          (args) => resolveMcp(args, invocation: true),
          (args, context) => mcp(args, context, invoke: true),
        ),
      },
    };
  }

  Json _sources(String key, [Json? snapshot]) {
    final raw =
        (snapshot ?? currentConfiguration?.call() ?? configuration)[key];
    if (raw == null) return {};
    if (raw is! Json || raw.length > 32) return {'$key:?': null};
    return {
      for (final entry in raw.entries)
        if (_sourceName.hasMatch(entry.key)) '$key:${entry.key}': entry.value,
      if (raw.keys.any((key) => !_sourceName.hasMatch(key))) '$key:?': null,
    };
  }

  Tool _tool(
    String name,
    String description,
    List<String> parameters,
    SideEffect effect,
    CapabilityResource Function(Json) resolve,
    Future<Json> Function(Json, ToolContext) start,
  ) {
    final schema = fields(parameters)..['description'] = description;
    if (parameters.contains('arguments')) {
      schema['properties']['arguments'] = {'type': 'object'};
    }
    return Tool(
      (_) => throw ToolFailure('capabilityPolicyRequired'),
      schema: schema,
      meta: ToolMeta(name, '1.0.0', effect, resourceKind: 'capability'),
      resolveCapability: (args) {
        if (schemaErrors(schema, args).isNotEmpty) {
          throw ToolFailure('invalidArguments');
        }
        return resolve(args);
      },
      discoveryRoles: _roles,
      credentialValues: name == _invoke ? () => secrets : null,
      start: start,
    );
  }

  Json _skillHeader(HarnessPolicy gate, String id, Object? entry) {
    try {
      final skill = _readSkill(
        id,
        _allowedSkillPath(gate, id, entry),
        headerOnly: true,
      );
      return {'id': id, 'description': _cleanText(skill.description, const [])};
    } on ToolFailure catch (error) {
      return {'id': id, 'status': error.reason};
    }
  }

  _Launch _launch(HarnessPolicy gate, Object? entry) {
    if (!_validMcp(entry)) throw ToolFailure('malformedMcpSource');
    final config = entry as Json;
    final credentials = _credentialKeys(config);
    final requested = {
      ...(config['passEnv'] as List? ?? []).cast<String>(),
      ...credentials,
    }.toList();
    final env = <String, String>{
      for (final key in [
        'SYSTEMROOT',
        'SystemRoot',
        'WINDIR',
        'TMPDIR',
        'TMP',
        'TEMP',
        'LANG',
      ])
        if (environment[key] != null) key: environment[key]!,
      for (final key in requested)
        if (environment[key] != null) key: environment[key]!,
    };
    final args = List<String>.from(config['args'] as List? ?? []);
    final command = gate.commands.resolve({
      'executable': config['executable'],
      'args': args,
      'cwd': config['cwd'] ?? '.',
      'env': {
        for (final key in requested)
          if (env.containsKey(key)) key: env[key],
      },
    });
    if (command['blocked'] == true) {
      return (
        command: command,
        environment: const {},
        secrets: const [],
        revision: digest({'command': command}),
      );
    }
    if (command['batch'] == true) throw ToolFailure('mcpBatchUnavailable');
    final cwd = command['cwd'] as String;
    final files = <String, String>{};
    for (final arg in args) {
      final value = arg.startsWith('--') && arg.contains('=')
          ? arg.substring(arg.indexOf('=') + 1)
          : arg;
      if (value.isEmpty) continue;
      try {
        final path = gate.workspace.resolve(
          p.posix.normalize(p.posix.join(cwd, value)),
        );
        if (FileSystemEntity.typeSync(path, followLinks: false) ==
            FileSystemEntityType.file) {
          files[value] = _fileDigest(File(path));
        }
      } catch (_) {
        throw ToolFailure('invalidMcpArgumentPath');
      }
    }
    return (
      command: command,
      environment: env,
      secrets: [
        for (final key in credentials)
          if (env[key]?.isNotEmpty == true) env[key]!,
      ]..sort((a, b) => b.length.compareTo(a.length)),
      revision: digest({
        'command': command,
        'executable':
            command['executableSha256'] ??
            _fileDigest(File(command['resolved'])),
        'files': files,
        'environment': env,
        'passEnv': requested,
        'secretEnv': credentials.toList()..sort(),
      }),
    );
  }

  String _cleanText(String value, List<String> secrets) {
    var safe = value.replaceAll(_unsafeText, '');
    for (final secret in secrets) {
      safe = safe.replaceAll(secret, '[redacted]');
    }
    return (redact?.call(safe) ?? safe).replaceAll(_unsafeText, '');
  }

  Json _visibleDescriptor(Json tool, List<String> secrets) {
    // Only prose can be rewritten. An identifier, schema key or enum
    // literally carrying a known credential makes the descriptor unusable.
    String structural(String value) {
      if (_cleanText(value, const []) != value || secrets.any(value.contains)) {
        throw ToolFailure('mcpUnsafeDescriptor');
      }
      return value;
    }

    Object? schema(Object? value) => switch (value) {
      Json node => {
        for (final entry in node.entries)
          entry.key: (entry.key == 'properties'
              ? {
                  for (final prop in (entry.value as Json).entries)
                    structural(prop.key): schema(prop.value),
                }
              : {'description', 'title'}.contains(entry.key) &&
                    entry.value is String
              ? _cleanText(entry.value as String, secrets)
              : entry.key == 'type'
              ? entry.value
              : entry.key == 'enum'
              ? [
                  for (final scalar in entry.value as List)
                    if (scalar is num &&
                            secrets.any(
                              (secret) => num.tryParse(secret) == scalar,
                            ) ||
                        scalar is bool && secrets.contains(scalar.toString()))
                      throw ToolFailure('mcpUnsafeDescriptor')
                    else
                      schema(scalar),
                ]
              : schema(entry.value)),
      },
      List list => list.map(schema).toList(),
      String text => structural(text),
      _ => value,
    };

    return {
      'id': tool['id'],
      'name': structural(tool['name']),
      'revision': tool['revision'],
      'effect': tool['effect'],
      'description': _cleanText(tool['description'], secrets),
      'inputSchema': schema(tool['inputSchema']),
    };
  }

  Json? _launchPreview(_Launch launch) {
    if (launch.command['blocked'] == true) return null;
    String display(String value) {
      if (value.length > 192) return '[omitted]';
      if (launch.secrets.contains(value) ||
          _cleanText(value, launch.secrets) != value) {
        return '[redacted]';
      }
      return value;
    }

    final args = <String>[];
    var hideNext = false;
    for (final arg in (launch.command['argsPrefix'] as List).cast<String>()) {
      final equals = arg.indexOf('=');
      final name = equals < 0 ? arg : arg.substring(0, equals);
      final flag = name.startsWith('-') || equals >= 0;
      final sensitive = flag && _credentialFlag.hasMatch(name);
      if (hideNext) {
        args.add('[redacted]');
      } else if (sensitive && equals >= 0) {
        args.add('${display(name)}=[redacted]');
      } else if (_authenticationText.hasMatch(arg)) {
        args.add('[redacted]');
      } else {
        args.add(display(arg));
      }
      hideNext = !hideNext && sensitive && equals < 0;
    }
    return {
      'executable': display(p.basename(launch.command['resolved'] as String)),
      'cwd': display(launch.command['cwd'] as String),
      'args': args,
      'resolvedPath': display(launch.command['resolved'] as String),
    };
  }
}

bool sameCapability(CapabilityResource target, Json? resource) =>
    resource?['kind'] == 'capability' &&
    resource?['id'] == target.id &&
    resource?['revision'] == target.revision;

void _bound(
  CapabilityResource target,
  ToolContext context,
  HarnessPolicy gate,
) {
  if (!sameCapability(target, context.resource) ||
      context.invocation?.workspace != gate.workspace.root ||
      context.invocation?.role != gate.role ||
      !target.roles.contains(gate.role)) {
    throw ToolFailure('capabilityChanged');
  }
}

String _id(Json args, Json sources) {
  final id = args['id'];
  if (id is! String || !sources.containsKey(id)) {
    throw ToolFailure('unknownCapability');
  }
  return id;
}

String _mcpSource(Json args, Json servers, {required bool invocation}) {
  if (!invocation) return _id(args, servers);
  final id = args['id'];
  if (id is! String) throw ToolFailure('unknownCapability');
  final parts = id.split(':');
  if (parts.length != 3 || !_toolName.hasMatch(parts.last)) {
    throw ToolFailure('unknownCapability');
  }
  return _id({'id': parts.take(2).join(':')}, servers);
}

bool _validMcp(Object? entry) {
  if (entry is! Json ||
      entry.keys.any(
        (key) => !{
          'executable',
          'args',
          'cwd',
          'passEnv',
          'secretEnv',
        }.contains(key),
      ) ||
      entry['executable'] is! String ||
      (entry['cwd'] ?? '.') is! String)
    return false;
  final args = entry['args'] ?? [];
  final ordinary = entry['passEnv'] ?? [], secret = entry['secretEnv'] ?? [];
  if (ordinary is! List || secret is! List) return false;
  final keys = [...ordinary, ...secret];
  return args is List &&
      args.length <= 32 &&
      args.every((arg) => arg is String && arg.length <= 1024) &&
      keys.length <= 32 &&
      keys.every(
        (key) =>
            key is String &&
            _envName.hasMatch(key) &&
            !_blockedEnv.hasMatch(key),
      );
}

typedef _Launch = ({
  Json command,
  Map<String, String> environment,
  List<String> secrets,
  String revision,
});

String _fileDigest(File file) {
  try {
    final input = file.openSync();
    try {
      final length = input.lengthSync();
      if (length > 128 * 1024 * 1024) throw ToolFailure('mcpSourceTooLarge');
      final output = _DigestSink();
      final hash = sha256.startChunkedConversion(output);
      for (var left = length; left > 0;) {
        final bytes = input.readSync(left > 65536 ? 65536 : left);
        if (bytes.isEmpty) throw ToolFailure('capabilityChanged');
        hash.add(bytes);
        left -= bytes.length;
      }
      if (input.readByteSync() != -1) throw ToolFailure('capabilityChanged');
      hash.close();
      return output.value.toString();
    } finally {
      input.closeSync();
    }
  } on FileSystemException {
    throw ToolFailure('mcpUnavailable');
  }
}

final class _DigestSink implements Sink<Digest> {
  late Digest value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

String _allowedSkillPath(HarnessPolicy gate, String id, Object? entry) {
  if (entry is! String) throw ToolFailure('malformedSkill');
  final String path;
  try {
    path = gate.workspace.resolve(p.posix.join(entry, 'SKILL.md'));
  } catch (_) {
    throw ToolFailure('skillUnavailable');
  }
  if (!gate.canDiscover(
    _activate,
    CapabilityResource(id, '', readPath: gate.workspace.relative(path)),
  )) {
    throw ToolFailure('skillDenied');
  }
  return path;
}

({String revision, String description, String instructions}) _readSkill(
  String id,
  String path, {
  bool headerOnly = false,
}) {
  try {
    if (FileSystemEntity.typeSync(path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw ToolFailure('skillUnavailable');
    }
    final handle = File(path).openSync();
    try {
      final bytes = handle.readSync(headerOnly ? 8192 : _skillLimit + 1);
      if (!headerOnly && bytes.length > _skillLimit)
        throw ToolFailure('skillTooLarge');
      final text = utf8.decode(bytes, allowMalformed: headerOnly);
      final header = RegExp(
        r'^---\r?\n([\s\S]*?)\r?\n---(?:\r?\n|$)',
      ).firstMatch(text);
      if (header == null || header.end > 8192)
        throw ToolFailure('malformedSkill');
      final lines = const LineSplitter().convert(header.group(1)!);
      final names = lines.where((line) => line.startsWith('name:')).toList();
      final descriptions = lines
          .where((line) => line.startsWith('description:'))
          .toList();
      if (names.length != 1 ||
          names.single.substring(5).trim() != id.split(':').last ||
          descriptions.length != 1)
        throw ToolFailure('malformedSkill');
      final description = descriptions.single.substring(12).trim();
      if (description.isEmpty ||
          description.length > 500 ||
          ['|', '>', '|-', '>-'].contains(description)) {
        throw ToolFailure('malformedSkill');
      }
      return (
        revision: headerOnly
            ? ''
            : digest({
                'path': path,
                'sha256': sha256.convert(bytes).toString(),
              }),
        description: description,
        instructions: headerOnly ? '' : text.substring(header.end),
      );
    } finally {
      handle.closeSync();
    }
  } on ToolFailure {
    rethrow;
  } on FormatException {
    throw ToolFailure('malformedSkill');
  } catch (_) {
    throw ToolFailure('skillUnavailable');
  }
}
