import 'dart:async';
import 'dart:convert';
import 'src/evidence_scope.dart';
import 'configuration.dart';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import 'capability.dart';
import 'credential_redaction.dart';
import 'model.dart';
import 'policy_host.dart';
import 'runtime.dart';
import 'src/capabilities/mcp_catalog.dart';
import 'src/capabilities/stdio_mcp.dart';
import 'src/capabilities/http_mcp.dart';
import 'src/capabilities/mcp_connection_manager.dart';
import 'src/capabilities/mcp_transport.dart';
import 'workspace.dart';

const _discover = 'capability_discover';
const _activate = 'skill_activate';
const _inspect = 'mcp_discover';
const _invoke = 'mcp_invoke';
const _roles = {'coding'};
const _skillLimit = 64 * 1024;
final _sourceName = RegExp(r'^[a-z0-9][a-z0-9_-]{0,47}$');
final _standardSkillName = RegExp(r'^[a-z0-9]+(?:-[a-z0-9]+)*$');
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

/// A standard .agents/skills directory admitted by the host, in precedence
/// order. The relative directory is resolved without symlinks beneath root.
typedef SkillDirectory = ({String root, String directory, String source});

typedef _DiscoveredSkill = ({SkillDirectory location, String path});

/// List metadata without fetching each document. IDs include the skills: prefix.
abstract interface class SkillSource {
  FutureOr<List<Json>> catalog();
  FutureOr<SkillDocument> load(String id);
}

/// Optional conditional read. Return null only if the id is still listed
/// and both the version and the content digest are unchanged.
abstract interface class ConditionalSkillSource implements SkillSource {
  FutureOr<SkillDocument?> loadIfChanged(
    String id,
    String version,
    String sha256,
  );
}

/// [version] is an opaque source revision. Trust additionally requires the
/// exact SHA-256 of the bytes in the operator's trustedSkills map.
class SkillDocument {
  SkillDocument(this.version, List<int> content)
    : bytes = List.unmodifiable(content),
      path = null,
      legacy = false,
      entry = null;
  SkillDocument._file(this.version, this.bytes, this.path, this.entry)
    : legacy = entry is String;
  final String version;
  final List<int> bytes;
  final String? path;
  final Object? entry;
  final bool legacy;
}

class _FileSkills implements SkillSource {
  _FileSkills(this.host, this.gate, this.snapshot);
  final Json snapshot;
  final LocalCapabilities host;
  final HarnessPolicy gate;
  @override
  List<Json> catalog() =>
      host._skillCatalog(gate, host._skills(gate, snapshot));
  @override
  SkillDocument load(String id) {
    final sources = host._skills(gate, snapshot, only: id);
    _id({'id': id}, sources);
    final entry = sources[id];
    final path = _allowedSkillPath(gate, id, entry);
    if (entry is String) _skillHeader(id, path, legacy: true);
    return SkillDocument._file(path, _skillBytes(path), path, entry);
  }
}

/// Sources admitted by the host's private configuration for this workspace.
final class LocalCapabilities {
  final Json configuration;
  final SkillSource? skillSource;
  final ConfigurationSource? _reload;
  static Future<LocalCapabilities> load(
    ConfigurationSource source, {
    SkillSource? skills,
    Map<String, String> environment = const {},
    String Function(String)? redact,
  }) async {
    return LocalCapabilities(
      await readHostSource('capabilities', source),
      environment: environment,
      redact: redact,
      skillSource: skills,
      reload: source,
    );
  }

  final Json Function()? currentConfiguration;
  final Map<String, String> environment;
  final String Function(String)? redact;
  final List<SkillDirectory> skillDirectories;

  final connections = McpConnectionManager();
  final _workspaceCatalogs = <String, Map<String, _Catalog>>{};

  Future<void> close() async {
    _workspaceCatalogs.clear();
    await connections.close();
  }

  LocalCapabilities(
    this.configuration, {
    required this.environment,
    this.currentConfiguration,
    this.redact,
    this.skillDirectories = const [],
    this.skillSource,
    ConfigurationSource? reload,
  }) : _reload = reload;

  /// Initializes and lists tools on one host-supplied server configuration.
  /// Uses a private connection and the supplied workspace command policy.
  Future<List<Json>> probeMcpServer(
    Json server, {
    required HarnessPolicy policy,
    Cancellation? cancellation,
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final config = jsonDecode(jsonEncode(server)) as Json;
    final launch = _launch(policy, config);
    if (launch.command['blocked'] == true) throw ToolFailure('mcpUnavailable');
    final manager = McpConnectionManager();
    try {
      return await manager.use(
        'probe',
        launch.revision,
        ToolContext(
          cancellation ?? Cancellation(),
          (_, _) {},
          null,
          timeout.inMilliseconds,
        ),
        () => _openMcp(
          policy,
          config,
          launch,
          legacySse: config['type'] == 'sse',
        ),
        (client) async {
          final catalog = await mcpCatalog(
            client,
            'probe',
            launch.revision,
            {},
          );
          final secrets = {
            ...launch.secrets,
            if (launch.command['kind'] == 'http') ..._headers(config).values,
          }.where((value) => value.isNotEmpty).toList();
          return [
            for (final tool in catalog.values)
              {
                for (final entry in _visibleDescriptor(tool, secrets).entries)
                  if (const {
                    'name',
                    'description',
                    'inputSchema',
                  }.contains(entry.key))
                    entry.key: entry.value,
              },
          ];
        },
      );
    } finally {
      await manager.close();
    }
  }

  Future<McpTransport> _openMcp(
    HarnessPolicy gate,
    Json config,
    _Launch launch, {
    bool legacySse = false,
  }) async {
    if (launch.command['kind'] == 'http') {
      return StreamableHttpMcpTransport(
        Uri.parse(config['url']),
        _headers(config),
        legacySse: legacySse,
      );
    }
    return StdioMcpTransport.open(
      launch.command['resolved'],
      List<String>.from(launch.command['argsPrefix']),
      gate.workspace.resolve(launch.command['cwd']),
      launch.environment,
      launch.secrets,
    );
  }

  final _observedCredentials = <String>{};
  bool get _dynamic => _reload != null || currentConfiguration != null;

  Iterable<String> get credentialEnvironment sync* {
    yield* _observedCredentials;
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
      ).values.where(validMcpSource).cast<Json>()) {
        yield* _credentialKeys(source);
      }
    }
  }

  Iterable<String> get secrets => evidenceValues(this, _readSecrets);

  Iterable<String> _readSecrets() sync* {
    for (final key in credentialEnvironment) {
      final value = environment[key];
      if (value != null && value.isNotEmpty) yield value;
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
    final scope = digest({
      'workspace': gate.workspaceId,
      'agent': gate.options.agent?.identity,
      if (gate.options.agent != null) 'session': gate.sessionScope,
    });
    final catalogs = _workspaceCatalogs.putIfAbsent(scope, () => {});
    String poolKey(String source) => '$scope\x00$source';
    final skills = skillSource;
    // A provider and its transport pool may be shared. The selected content
    // and configuration snapshot belong to this gate, never to another turn.
    Json current = configuration;
    Json settings() => currentConfiguration?.call() ?? current;
    Future<Json> reload() async {
      if (_reload == null) return settings();
      final snapshot = await readHostSource('capabilities', _reload);
      for (final source in _sources(
        'mcp',
        snapshot,
      ).values.where(validMcpSource).cast<Json>()) {
        _observedCredentials.addAll(_credentialKeys(source));
      }
      current = snapshot;
      return snapshot;
    }

    Future<Json> authority() => _authority(gate, reload, settings);

    final selected = <String, (SkillDocument, Json)>{};
    Future<(SkillDocument, Json)> loadSkill(String id) async {
      if (skills != null && !_validSkillId(id))
        throw ToolFailure('unknownCapability');
      if (!gate.canDiscover(_activate, CapabilityResource(id, '1')))
        throw ToolFailure('skillDenied');
      if (skills == null) {
        final config = await authority();
        return (_FileSkills(this, gate, config).load(id), config);
      }
      final prior = selected[id]?.$1;
      final SkillDocument item;
      if (skills is ConditionalSkillSource && prior != null) {
        item =
            await readHostSource(
              'skill',
              () => skills.loadIfChanged(
                id,
                prior.version,
                sha256.convert(prior.bytes).toString(),
              ),
            ) ??
            prior;
      } else {
        if (!(await _hostCatalog()).any((item) => item['id'] == id))
          throw ToolFailure('skillDenied');
        item = await readHostSource('skill', () => skills.load(id));
      }
      final pins = await authority();
      if (!gate.canDiscover(_activate, CapabilityResource(id, '1')))
        throw ToolFailure('skillDenied');
      return (item, pins);
    }

    if (skillSource != null || _reload != null) {
      gate.onRefresh((name, args) async {
        if (name == _activate && skillSource != null) {
          final id = args['id'];
          if (id is! String) throw ToolFailure('unknownCapability');
          selected[id] = await loadSkill(id);
        } else if (name == _discover ||
            name == _activate ||
            name.startsWith('mcp')) {
          await reload();
        }
      });
    }
    Json scopedServers(Json snapshot) {
      final sources = _sources('mcp', snapshot);
      if (gate.options.agent case final agent?) {
        sources.removeWhere(
          (id, _) => !agent.allowsCapability(CapabilityResource(id, '1')),
        );
      }
      return sources;
    }

    Json servers() => scopedServers(settings());
    bool configuredSkills() =>
        skillSource != null ||
        _sources('skills', settings()).isNotEmpty ||
        skillDirectories.any((location) => _skillDirectory(location) != null);
    bool available(Object? source) =>
        gate.commandsAvailable || source is Json && source.containsKey('url');
    bool configuredServers() => servers().values.any(available);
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
      final id = args['id'] as String;
      if (skills == null) {
        final config = settings();
        return _activation(
          gate,
          id,
          _FileSkills(this, gate, config).load(id),
          config,
        );
      }
      final value = selected[id] ?? (throw ToolFailure('skillUnavailable'));
      return _activation(gate, id, value.$1, value.$2);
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

    bool visibleTool(
      String source,
      CapabilityResource target,
      Json descriptor,
    ) {
      final resource = CapabilityResource(
        descriptor['id'],
        descriptor['revision'],
        command: target.command,
      );
      return gate.canDiscover(_invoke, resource) &&
          gate.canDiscover(
            _directName(source.substring(4), descriptor['name']),
            resource,
          );
    }

    Future<(Map<String, Json>, List<Json>)> refreshCatalog(
      McpTransport client,
      String source,
      String revision,
      List<String> masked, {
      Future<void> Function()? recheck,
    }) async {
      final version = client.catalogVersion;
      final permission = gate.tighteningRevision;
      final catalog = await mcpCatalog(client, source, revision, reserved);
      // Both first discovery and a notification refresh publish metadata.
      // Verify the source and the current permissions after the network wait.
      if (recheck != null) {
        await recheck();
      } else {
        await authority();
      }
      final target = resolveMcp({'id': source}, invocation: false);
      if (target.revision != revision ||
          permission != gate.tighteningRevision ||
          !gate.canDiscover(_inspect, target)) {
        throw ToolFailure('capabilityChanged');
      }
      if (client.closed || version != client.catalogVersion)
        throw ToolFailure('mcpCatalogChanged');
      // Cache only sanitized, permission-neutral metadata. Each consumer
      // filters its own view, including after a deny is revoked.
      final descriptors = [
        for (final tool in catalog.values) _visibleDescriptor(tool, masked),
      ];
      catalogs[source] = (
        revision: revision,
        client: client,
        version: version,
        tools: descriptors,
      );
      return (catalog, descriptors);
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
      final permissionModeRevision = gate.tighteningRevision;
      if (target.revision.split('.').first != launch.revision ||
          launch.command['blocked'] == true) {
        throw ToolFailure('capabilityChanged');
      }
      final secrets = launch.secrets;
      Future<void> recheck() async {
        final latest = scopedServers(await authority());
        if (permissionModeRevision != gate.tighteningRevision ||
            context.cancellation.cancelled ||
            _launch(gate, latest[source]).revision != launch.revision ||
            !gate.canDiscover(
              _inspect,
              CapabilityResource(
                source,
                launch.revision,
                command: launch.command,
              ),
            )) {
          throw ToolFailure('capabilityChanged');
        }
      }

      return connections.use(
        poolKey(source),
        launch.revision,
        context,
        () async {
          await recheck();
          return _openMcp(gate, sources[source] as Json, launch);
        },
        (client) async {
          await recheck();
          final version = client.catalogVersion;
          final (catalog, descriptors) = await refreshCatalog(
            client,
            source,
            launch.revision,
            secrets,
            recheck: recheck,
          );
          if (!invoke)
            return {
              'status': 'ok',
              'tools': [
                for (final d in descriptors)
                  if (visibleTool(source, target, d))
                    {...d, 'inputSchema': mcpModelSchema(d['inputSchema'])},
              ],
            };
          final tool = catalog[args['id']];
          if (tool == null || tool['revision'] != target.revision) {
            throw ToolFailure('mcpRediscoveryRequired');
          }
          final decision = gate.decision(_invoke, gate.tools[_invoke]!, args);
          if (!gate.canDiscover(
                _directName(source.substring(4), tool['name']),
                target,
              ) ||
              decision['verdict'] == 'deny' ||
              permissionModeRevision != gate.tighteningRevision ||
              !sameCapability(target, decision['resource'])) {
            throw ToolFailure('capabilityChanged');
          }
          final payload = args['arguments'];
          if (payload is! Json ||
              schemaErrors(tool['inputSchema'] as Json, payload).isNotEmpty) {
            throw ToolFailure('invalidMcpArguments');
          }
          final saved = catalogs[source];
          if (client.closed ||
              !identical(saved?.client, client) ||
              saved?.version != version ||
              client.catalogVersion != version) {
            throw ToolFailure('mcpRediscoveryRequired');
          }
          final result = await client.request('tools/call', {
            'name': tool['name'],
            'arguments': payload,
          });
          final content = mcpTextResult(result);
          final responseSecrets = {...secrets};
          redactCredentialPayload(
            payload,
            knownScalar: (value) => matchesCredentialScalar(value, secrets),
            found: responseSecrets.add,
          );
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

    Map<String, Tool> aliases() {
      final result = <String, Tool>{};
      final configured = servers();
      for (final entry in catalogs.entries) {
        final source = entry.key, saved = entry.value;
        if (saved.client.closed ||
            saved.version != saved.client.catalogVersion ||
            !configured.containsKey(source))
          continue;
        final CapabilityResource target;
        try {
          target = resolveMcp({'id': source}, invocation: false);
        } on ToolFailure {
          continue;
        }
        if (target.revision != saved.revision ||
            !gate.canDiscover(_inspect, target))
          continue;
        for (final descriptor in saved.tools) {
          if (!visibleTool(source, target, descriptor)) continue;
          final name = _directName(source.substring(4), descriptor['name']);
          Json wrap(Json args) => {
            'id': descriptor['id'],
            'revision': descriptor['revision'],
            'arguments': args,
          };
          result[name] = ConnectedTool(
            (_) => throw ToolFailure('capabilityPolicyRequired'),
            schema: {
              ...descriptor['inputSchema'] as Json,
              'description': descriptor['description'],
            },
            modelSchema: {
              ...mcpModelSchema(descriptor['inputSchema']),
              'description': descriptor['description'],
            },
            meta: ToolMeta(
              name,
              '1.0.0',
              SideEffect.exec,
              resourceKind: 'capability',
            ),
            resolveCapability: (args) =>
                resolveMcp(wrap(args), invocation: true),
            discoveryRoles: _roles,
            credentialValues: () => secrets,
            start: (args, context) => mcp(wrap(args), context, invoke: true),
          );
        }
      }
      return result;
    }

    Map<String, Tool> mcpTools() => configuredServers()
        ? {
            _inspect: _tool(
              _inspect,
              'Connect to a configured MCP server and discover its tools.',
              const ['id'],
              SideEffect.exec,
              (args) => resolveMcp(args, invocation: false),
              (args, context) => mcp(args, context, invoke: false),
            ),
            _invoke: _tool(
              _invoke,
              'Invoke a discovered MCP tool on a configured server '
              'using its qualified id and revision. This is an external effect.',
              const ['id', 'revision', 'arguments'],
              SideEffect.exec,
              (args) => resolveMcp(args, invocation: true),
              (args, context) => mcp(args, context, invoke: true),
            ),
          }
        : {};

    Map<String, Tool> activationTools() => {
      if (configuredSkills())
        _activate: _tool(
          _activate,
          'Open an available Skill. Request each tool it '
          'suggests separately through the normal tool interface.',
          const ['id'],
          SideEffect.exec,
          resolveSkill,
          (args, context) async {
            final id = args['id'] as String;
            final (item, config) = await loadSkill(id);
            final target = _activation(gate, id, item, config);
            _bound(target, context, gate);
            final skill = _parseSkill(
              id,
              _skillText(item.bytes),
              legacy: item.legacy,
            );
            return {
              'status': 'ok',
              'id': id,
              'trust': target.trustedSkill ? 'trusted' : 'untrusted',
              'instructions': _cleanText(skill.instructions, secrets.toList()),
            };
          },
        ),
    };

    gate.refreshConnectedTools = () async {
      final sources = scopedServers(await authority());
      catalogs.removeWhere((key, entry) {
        if (!sources.containsKey(key)) return true;
        try {
          return entry.revision != _launch(gate, sources[key]).revision;
        } on ToolFailure {
          return true;
        }
      });
      for (final entry in catalogs.entries.toList()) {
        final saved = entry.value, source = entry.key;
        if (saved.client.closed || saved.version == saved.client.catalogVersion)
          continue;
        try {
          final target = resolveMcp({'id': source}, invocation: false);
          if (target.revision != saved.revision ||
              !gate.canDiscover(_inspect, target))
            continue;
          await connections.use(
            poolKey(source),
            saved.revision,
            ToolContext(Cancellation(), (_, _) {}),
            () async => throw ToolFailure('mcpRediscoveryRequired'),
            (client) async {
              if (!identical(client, saved.client)) return;
              await refreshCatalog(
                client,
                source,
                saved.revision,
                secrets.toList(),
              );
            },
          );
        } on ToolFailure catch (e) {
          // A notification during tools/list leaves this snapshot dirty.
          // Keep it available for the next model turn to refresh.
          if (e.reason != 'mcpCatalogChanged') catalogs.remove(source);
        }
      }
      return {
        if (_dynamic) ...activationTools(),
        if (_dynamic) ...mcpTools(),
        ...aliases(),
      };
    };
    return {
      if (gate.options.storedRules == null) ...aliases(),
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
          final hosted = skills == null ? null : await _hostCatalog();
          final snapshot = await authority();
          final headers = hosted == null
              ? _FileSkills(this, gate, snapshot).catalog()
              : _visibleSkills(gate, hosted);
          final active = aliases();
          return {
            'status': 'ok',
            'host': [
              for (final entry in context.toolInventory)
                if (!(entry['id'] as String).startsWith('mcp__') &&
                    !{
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
              for (final entry in active.entries)
                {
                  'id': entry.key,
                  'effect': entry.value.metaFor(entry.key).sideEffect.name,
                  'inputSchema': entry.value.modelSchema,
                },
            ],
            'skills': headers,
            'mcp': [
              for (final entry in servers().entries)
                if (gate.canDiscover(
                  _inspect,
                  CapabilityResource(entry.key, '1'),
                ))
                  {
                    'id': entry.key,
                    'status': !validMcpSource(entry.value)
                        ? 'malformed'
                        : available(entry.value)
                        ? 'configured'
                        : 'unavailable',
                  },
            ],
          };
        },
      ),
      ...activationTools(),
      ...mcpTools(),
    };
  }

  bool _validSkillId(String id) =>
      id.startsWith('skills:') &&
      id.length <= 71 &&
      _standardSkillName.hasMatch(id.substring(7));

  // Bracket the rules read with two configuration snapshots. The
  // authorization point is the rules snapshot, provided configuration was
  // stable across it. Include a monotonic revision to detect change-back.
  Future<Json> _authority(
    HarnessPolicy gate,
    Future<Json> Function() reload,
    Json Function() settings,
  ) async {
    gate.options.agent?.checkAuthority();
    final before = _reload == null ? settings() : await reload();
    if (gate.options.storedRules == null) return before;
    final version = digest(before);
    await gate.refreshRules();
    final after = _reload == null ? settings() : await reload();
    gate.options.agent?.checkAuthority();
    if (digest(after) != version) throw ToolFailure('capabilityChanged');
    return after;
  }

  Future<List<Json>> catalog(HarnessPolicy gate) async {
    final hosted = skillSource == null ? null : await _hostCatalog();
    final snapshot = await _authority(
      gate,
      () => readHostSource('capabilities', _reload!),
      () => currentConfiguration?.call() ?? configuration,
    );
    return hosted == null
        ? _FileSkills(this, gate, snapshot).catalog()
        : _visibleSkills(gate, hosted);
  }

  List<Json> _visibleSkills(HarnessPolicy gate, List<Json> headers) => [
    for (final header in headers)
      if (gate.canDiscover(_activate, CapabilityResource(header['id'], '1')))
        header,
  ];

  Future<List<Json>> _hostCatalog() async {
    final result = <Json>[];
    final seen = <String>{};
    final masked = secrets.toList();
    for (final item in await readHostSource(
      'skill catalog',
      skillSource!.catalog,
    )) {
      final id = item['id'], description = item['description'];
      if (id is! String ||
          !_validSkillId(id) ||
          description is! String ||
          description.length > 1024 ||
          !seen.add(id))
        throw ToolFailure('malformedSkill');
      result.add({
        'id': id,
        'name': id.substring(7),
        'description': _cleanText(description, masked),
        'source': 'host',
      });
    }
    return result;
  }

  CapabilityResource _activation(
    HarnessPolicy gate,
    String id,
    SkillDocument item,
    Json snapshot,
  ) {
    if (item.bytes.length > _skillLimit) throw ToolFailure('skillTooLarge');
    final hash = sha256.convert(item.bytes).toString();
    final pins = snapshot['trustedSkills'];
    final path = item.path;
    if (path == null) {
      if (item.version.isEmpty) throw ToolFailure('malformedSkill');
      final trusted = pins is Json && pins[id.substring(7)] == hash;
      return CapabilityResource(
        id,
        digest({'version': item.version, 'sha256': hash}),
        requiresApproval: !trusted,
        trustedSkill: trusted,
      );
    }
    final entry = item.entry;
    final directory = p.dirname(path);
    final parent = p.dirname(directory);
    final standard =
        p.basename(parent) == 'skills' &&
        p.basename(p.dirname(parent)) == '.agents';
    final trusted =
        standard && pins is Json && pins[p.basename(directory)] == hash;
    return _skillResource(
      gate,
      id,
      entry,
      path,
      digest({'path': path, 'sha256': hash}),
      trusted: trusted,
    );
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
    final tool = Tool(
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
    if (!_dynamic || !{_invoke, _inspect, _activate}.contains(name))
      return tool;
    return ConnectedTool(
      tool.execute,
      schema: tool.schema,
      modelSchema: tool.modelSchema,
      meta: tool.meta,
      resolveCapability: tool.resolveCapability,
      discoveryRoles: tool.discoveryRoles,
      credentialValues: tool.credentialValues,
      start: tool.start,
    );
  }

  Json _skills(HarnessPolicy gate, Json snapshot, {String? only}) {
    final sources = _sources('skills', snapshot);
    final agent = gate.options.agent;
    if (agent != null) {
      bool admitted(String id) =>
          agent.allowsCapability(CapabilityResource(id, '1'));
      sources.removeWhere((id, _) => !admitted(id));
    }
    for (final location in skillDirectories) {
      try {
        final dir = _skillDirectory(location);
        if (dir == null) continue;
        final entries =
            dir.listSync(followLinks: false).whereType<Directory>().toList()
              ..sort((a, b) => a.path.compareTo(b.path));
        for (final entry in entries) {
          final name = p.basename(entry.path);
          final id = 'skills:$name';
          if (only != null && only != id ||
              agent?.allowsCapability(CapabilityResource(id, '1')) == false)
            continue;
          if (name.length > 64 ||
              !_standardSkillName.hasMatch(name) ||
              sources.containsKey(id))
            continue;
          final candidate = (
            location: location,
            path: p.posix.join(location.directory, name, 'SKILL.md'),
          );
          try {
            final path = _allowedSkillPath(gate, id, candidate);
            _skillHeader(id, path);
            sources[id] = candidate;
          } on ToolFailure catch (e) {
            // A denied higher-priority source must not select a different
            // source under the same ID.
            if (e.reason == 'skillDenied') sources[id] = candidate;
          }
        }
      } on FileSystemException {
        continue;
      } on ArgumentError {
        continue;
      }
    }
    return sources;
  }

  /// Metadata for the terminal and for the model's existing discovery tool.
  List<Json> skillCatalog(HarnessPolicy gate) => _FileSkills(
    this,
    gate,
    currentConfiguration?.call() ?? configuration,
  ).catalog();

  List<Json> _skillCatalog(HarnessPolicy gate, Json sources) => [
    for (final entry in sources.entries)
      if (gate.canDiscover(_activate, CapabilityResource(entry.key, '1')))
        _catalogEntry(gate, entry.key, entry.value),
  ];

  Json _catalogEntry(HarnessPolicy gate, String id, Object? entry) {
    final source = entry is _DiscoveredSkill
        ? _cleanText(entry.location.source, secrets.toList())
        : 'configured';
    try {
      final path = _allowedSkillPath(gate, id, entry);
      final skill = _skillHeader(id, path, legacy: entry is String);
      return {
        'id': id,
        'name': id.split(':').last,
        'description': _cleanText(skill, secrets.toList()),
        'source': source,
      };
    } on ToolFailure catch (error) {
      return {'id': id, 'source': source, 'status': error.reason};
    }
  }

  _Launch _launch(HarnessPolicy gate, Object? entry) {
    if (!validMcpSource(entry)) throw ToolFailure('malformedMcpSource');
    final config = entry as Json;
    if (config.containsKey('url')) {
      final headers = _headers(config);
      final uri = Uri.parse(config['url']);
      return (
        command: {'kind': 'http', 'origin': uri.origin},
        environment: const {},
        secrets: [
          for (final key in _credentialKeys(config))
            if (environment[key]?.isNotEmpty == true) environment[key]!,
        ],
        revision: digest({
          'configuration': config,
          'headers': headers,
          'credentials': {
            for (final key in _credentialKeys(config)) key: environment[key],
          },
        }),
      );
    }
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
      'executable': config['executable'] ?? config['command'],
      'args': args,
      'cwd': config['cwd'] ?? '.',
      'env': {
        for (final key in requested)
          if (env.containsKey(key)) key: env[key],
      },
    }, useSandbox: false);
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
    // Only prose can be rewritten. A structural schema value carrying a
    // known credential makes the descriptor unusable.
    String structural(String value, {bool keyword = false}) {
      final credential = keyword
          ? secrets.contains(value)
          : secrets.any(value.contains);
      if (_cleanText(value, const []) != value || credential) {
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
              : entry.key == 'type' && entry.value is String
              ? structural(entry.value as String, keyword: true)
              : schema(entry.value)),
      },
      List list => list.map(schema).toList(),
      String text => structural(text),
      _ when matchesCredentialScalar(value, secrets) => throw ToolFailure(
        'mcpUnsafeDescriptor',
      ),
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

  Map<String, String> _headers(Json config) => {
    for (final entry in (config['headers'] as Json? ?? {}).entries)
      entry.key: (entry.value as String).replaceAllMapped(
        _envReference,
        (m) => environment[m[1]] ?? (throw ToolFailure('mcpMissingSecret')),
      ),
  };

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

    if (launch.command['kind'] == 'http')
      return {'origin': display(launch.command['origin'])};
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
      target.trustedSkill != (context.resource?['trustedSkill'] == true) ||
      context.invocation?.workspace != gate.workspaceId ||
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

String _directName(String source, String tool) {
  final name = 'mcp__${source}__${tool}';
  if (name.length <= 64 &&
      !source.endsWith('_') &&
      !tool.startsWith('_') &&
      !source.contains('__') &&
      !tool.contains('__') &&
      RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(name))
    return name;
  String prefix(String value) => value
      .substring(0, value.length.clamp(0, 18))
      .replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
  final suffix = digest({'source': source, 'tool': tool}).substring(0, 16);
  return 'mcp__${prefix(source)}__${prefix(tool)}__$suffix';
}

final _envReference = RegExp(r'\$\{([A-Za-z_][A-Za-z0-9_]*)\}');

bool validMcpSource(Object? entry) {
  if (entry is! Json) return false;
  if (entry.containsKey('url')) {
    final uri = entry['url'] is String ? Uri.tryParse(entry['url']) : null;
    final headers = entry['headers'] ?? <String, dynamic>{};
    final keys = entry['secretEnv'] ?? [];
    if (uri == null ||
        !['http', 'https'].contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.queryParameters.keys.any(isCredentialName) ||
        uri.hasFragment ||
        entry.keys.any(
          (k) => !{'type', 'url', 'headers', 'secretEnv'}.contains(k),
        ) ||
        ![null, 'http', 'sse', 'streamable-http'].contains(entry['type']) ||
        headers is! Json ||
        headers.length > 32 ||
        keys is! List ||
        keys.length > 32 ||
        keys.any((k) => k is! String || !_envName.hasMatch(k)))
      return false;
    return headers.entries.every((e) {
      if (!RegExp(r'^[a-zA-Z0-9-]{1,80}$').hasMatch(e.key) ||
          {
            'host',
            'connection',
            'content-length',
            'transfer-encoding',
            'mcp-session-id',
            'mcp-protocol-version',
            'accept',
            'content-type',
          }.contains(e.key.toLowerCase()) ||
          e.value is! String)
        return false;
      final value = e.value as String;
      if (value.length > 2048 || value.contains(RegExp(r'[\x00-\x1f\x7f]')))
        return false;
      final refs = _envReference.allMatches(value);
      if (refs.any((m) => !keys.contains(m[1]))) return false;
      if (isCredentialName(e.key))
        return RegExp(
          r'^(?:(?:Bearer|Basic) )?\$\{[A-Za-z_][A-Za-z0-9_]*\}$',
          caseSensitive: false,
        ).hasMatch(value);
      return true;
    });
  }
  if (entry.keys.any(
        (key) => !{
          'type',
          'command',
          'executable',
          'args',
          'cwd',
          'passEnv',
          'secretEnv',
        }.contains(key),
      ) ||
      ![null, 'stdio'].contains(entry['type']) ||
      (entry['command'] ?? entry['executable']) is! String ||
      entry.containsKey('command') && entry.containsKey('executable') ||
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

typedef _Catalog = ({
  String revision,
  McpTransport client,
  int version,
  List<Json> tools,
});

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

Directory? _skillDirectory(SkillDirectory location) {
  try {
    final scope = Workspace(Directory(location.root));
    if (!p.equals(scope.root, location.root)) return null;
    final dir = Directory(scope.resolve(location.directory));
    return dir.existsSync() ? dir : null;
  } on FileSystemException {
    return null;
  } on ArgumentError {
    return null;
  }
}

CapabilityResource _skillResource(
  HarnessPolicy gate,
  String id,
  Object? entry,
  String path,
  String revision, {
  bool trusted = false,
}) => CapabilityResource(
  id,
  revision,
  readPath: p.isWithin(gate.workspaceId, path)
      ? gate.workspace.relative(path)
      : null,
  requiresApproval: entry is _DiscoveredSkill && !trusted,
  trustedSkill: trusted,
);

String _allowedSkillPath(HarnessPolicy gate, String id, Object? entry) {
  final String path;
  try {
    if (entry is String) {
      path = gate.workspace.resolve(p.posix.join(entry, 'SKILL.md'));
    } else if (entry is _DiscoveredSkill) {
      final scope = Workspace(Directory(entry.location.root));
      if (!p.equals(scope.root, entry.location.root)) {
        throw ToolFailure('skillUnavailable');
      }
      path = scope.resolve(entry.path);
    } else {
      throw ToolFailure('malformedSkill');
    }
  } on ToolFailure {
    rethrow;
  } catch (_) {
    throw ToolFailure('skillUnavailable');
  }
  if (!gate.canDiscover(_activate, _skillResource(gate, id, entry, path, ''))) {
    throw ToolFailure('skillDenied');
  }
  return path;
}

RandomAccessFile _openSkill(String path) {
  try {
    if (FileSystemEntity.typeSync(path, followLinks: false) !=
            FileSystemEntityType.file ||
        !p.equals(File(path).resolveSymbolicLinksSync(), path)) {
      throw ToolFailure('skillUnavailable');
    }
    return File(path).openSync();
  } on FileSystemException {
    throw ToolFailure('skillUnavailable');
  }
}

T _withSkill<T>(String path, T Function(RandomAccessFile) read) {
  try {
    final handle = _openSkill(path);
    try {
      return read(handle);
    } finally {
      handle.closeSync();
    }
  } on FileSystemException {
    throw ToolFailure('skillUnavailable');
  } on FormatException {
    throw ToolFailure('malformedSkill');
  }
}

List<int> _skillBytes(String path) => _withSkill(path, (handle) {
  final bytes = handle.readSync(_skillLimit + 1);
  if (bytes.length > _skillLimit) throw ToolFailure('skillTooLarge');
  return bytes;
});

String _skillText(List<int> bytes) {
  try {
    return utf8.decode(bytes);
  } on FormatException {
    throw ToolFailure('malformedSkill');
  }
}

String _skillHeader(String id, String path, {bool legacy = false}) =>
    _withSkill(path, (handle) {
      final header = <int>[];
      var lines = 0, start = 0;
      while (header.length < 8192) {
        final byte = handle.readByteSync();
        if (byte != -1) header.add(byte);
        if (byte != 10 && byte != -1) continue;
        var end = header.length;
        if (end > start && header[end - 1] == 10) end--;
        if (end > start && header[end - 1] == 13) end--;
        final delimiter =
            end - start == 3 &&
            header[start] == 45 &&
            header[start + 1] == 45 &&
            header[start + 2] == 45;
        if (lines == 0 && !delimiter) break;
        if (lines++ > 0 && delimiter) {
          return _parseSkill(
            id,
            utf8.decode(header),
            legacy: legacy,
          ).description;
        }
        if (byte == -1) break;
        start = header.length;
      }
      throw ToolFailure('malformedSkill');
    });

({String description, String instructions}) _parseSkill(
  String id,
  String text, {
  bool legacy = false,
}) {
  final header = RegExp(
    r'^---\r?\n([\s\S]*?)\r?\n---(?:\r?\n|$)',
  ).firstMatch(text);
  if (header == null || header.end > 8192) throw ToolFailure('malformedSkill');
  final source = header.group(1)!;
  final name = id.split(':').last;
  String? description;
  try {
    final metadata = loadYaml(source);
    if (metadata is YamlMap &&
        metadata['name'] == name &&
        metadata['description'] is String) {
      description = (metadata['description'] as String).trim();
    }
  } on YamlException {
    // Explicit sources also accept the original single-line header.
  }
  if (description == null && legacy) {
    final lines = const LineSplitter().convert(source);
    final names = lines.where((line) => line.startsWith('name:')).toList();
    final descriptions = lines
        .where((line) => line.startsWith('description:'))
        .toList();
    if (names.length == 1 &&
        names.single.substring(5).trim() == name &&
        descriptions.length == 1) {
      final value = descriptions.single.substring(12).trim();
      if (value.length <= 500 &&
          !const ['|', '>', '|-', '>-'].contains(value)) {
        description = value;
      }
    }
  }
  if (description == null || description.isEmpty || description.length > 1024) {
    throw ToolFailure('malformedSkill');
  }
  return (description: description, instructions: text.substring(header.end));
}
