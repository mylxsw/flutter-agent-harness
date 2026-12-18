import 'scripted_client.dart';
import 'interactions.dart';
import 'slash.dart';
import 'redaction.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'host.dart' show HarnessHost, IoTerminal;

import 'package:path/path.dart' as p;
import 'package:flutter_agent_harness/credential_redaction.dart';
import 'package:flutter_agent_harness/durable.dart';
import 'package:flutter_agent_harness/engine.dart';
import 'package:flutter_agent_harness/local_capabilities.dart';
import 'package:flutter_agent_harness/input_policy.dart';
import 'package:flutter_agent_harness/policy.dart';
import 'package:flutter_agent_harness/policy_host.dart';
import 'package:flutter_agent_harness/rules.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:flutter_agent_harness/sandbox.dart';
import 'package:flutter_agent_harness/transcript.dart';
import 'package:flutter_agent_harness/workspace.dart';
import 'package:flutter_agent_harness/http_transport.dart';

import 'catalog.dart';
import 'config.dart';
import 'init.dart';
import 'l10n.dart';
import 'providers.dart';
import 'project_memory.dart';

import 'package:flutter_agent_harness/configuration.dart';

import 'usage.dart';
import 'workspace_info.dart';
import 'workspace_capabilities.dart';
import 'agent_settings.dart';
import 'mcp_command.dart';
import 'hook_commands.dart';
import 'remote_session.dart';
import '../version.dart';

export '../version.dart' show harnessVersion;
part 'commands.dart';

String noModelMessage(Lang l) => l(
  'No model configured. Run harness init to choose a connection, or run harness --model scripted for the demo.',
  '还没有配置模型。运行 harness init 选择连接，或运行 harness --model scripted 查看演示。',
);

const commands = '''/help                         Show commands.
/model [MODEL|ALIAS]          List or switch models (words match by name).
/provider [NAME]              List connections or switch to one.
/connect [NAME]               Add a connection or replace its API key.
/permissions [MODE]           Choose a permission mode.
/sandbox                      Toggle the OS sandbox for this session.
/mcp                          Manage MCP servers.
/skills                       List available skills and sources.
/memory [show|refresh]        Edit, show or refresh project memory.
/rules [list|revoke ID]       Inspect or revoke permissions.
/sessions                     List workspace sessions.
/tasks                        Show current and completed tasks.
/team                         Show shared work and accepted results.
/agent                        Show the conversation owner.
/return                       Cancel any paused expert turn and return.
/resume-expert                Resume a paused expert turn.
/resolve-expert CALL RECEIPT  Record an independently verified outcome.
/new                          Start a fresh conversation.
/resume [ID]                  Open a workspace session.
/branch                       Branch from a message in the full-screen UI.
/status                       Show session and usage.
/usage                        Show token usage for this session.
/config                       Show effective configuration.
/compact [inspect|now]        Compact context, or inspect without changing it.
/resolve CALL [--terminate]   Reconcile an interrupted effect.
/exit, /quit                  Leave harness.

default asks before file writes and commands.
Select bypassPermissions in /permissions and press Enter once to apply it to the next turn.
In the full-screen UI, Shift+Tab cycles default, acceptEdits, plan and bypassPermissions.''';

/// `/model` matched more than one model.
class AmbiguousModel extends FormatException {
  final List<String> matches;
  AmbiguousModel(String query, this.matches)
    : super(
        'Several models match $query: ${matches.take(8).join(', ')}${matches.length > 8 ? ', …' : ''}. Type more of the name.',
      );
}

typedef ExecOptions = ({int? maxTurns, int? budgetMicros});

Json? executionPrices(Json profile, int? cliBudget) {
  final prices =
      profile['prices'] as Json? ??
      (cliBudget != null && profile['provider'] == 'scripted'
          ? <String, dynamic>{
              'currency': 'USD',
              'inputPerMillion': 1,
              'outputPerMillion': 1,
            }
          : null);
  if (cliBudget != null && prices?['currency'] != 'USD') {
    throw const FormatException(
      '--budget-usd requires USD prices for the selected model.',
    );
  }
  return prices;
}

String? configuredModelSpec(Settings config) =>
    config.agents[config.flags['--agent']]?.model ??
    config.flags['--profile'] ??
    config.flags['--model'] ??
    config.defaultModel ??
    (config.aliases.length == 1 ? config.aliases.keys.single : null) ??
    config.favorites.firstOrNull;

Json resolveModelSelection(
  Settings config,
  Catalog catalog,
  String spec, {
  Json? current,
  bool expert = false,
}) {
  if (!expert &&
      current == null &&
      config.flags.containsKey('--profile') &&
      !config.aliases.containsKey(spec))
    throw FormatException('Unknown profile $spec.');
  if (spec.trim().isEmpty || spec.endsWith('/'))
    throw const FormatException('Expected a model ID or alias.');
  if (spec == 'scripted' || spec == 'scripted:test') {
    // `scripted` is the offline demo; `scripted:test` keeps the
    // instruction-driven test model.
    return {
      'provider': 'scripted',
      'model': spec == 'scripted' ? 'demo' : 'test',
      'permissionMode': config.defaultPermissionMode,
      'stream': true,
      'uiLanguage': config.lang.zh ? 'zh' : 'en',
    };
  } else if (config.aliases.containsKey(spec) || spec.contains('/')) {
    return catalog.resolve(spec);
  } else if (current == null) {
    final connection = config.defaultModel == null
        ? null
        : catalog.resolve(config.defaultModel!)['connection'];
    if (connection == null)
      throw FormatException('Unknown provider for model $spec.');
    return catalog.resolve('$connection/$spec');
  } else {
    final found = catalog.match(
      spec,
      using: current['connection'] ?? current['provider'],
    );
    // As designed: one match switches, wherever it is; several open the
    // list. The notice names the connection, so a move is never silent.
    if (found.length > 1) throw AmbiguousModel(spec, found);
    if (found.length == 1) {
      return catalog.resolve(found.single);
    } else if (current['connection'] != null) {
      return catalog.resolve('${current['connection']}/$spec');
    } else {
      return {...current, 'model': spec, 'profile': null};
    }
  }
}

SandboxPolicy controllerSandboxPolicy(
  String workspace, {
  required String configPath,
  required String storePath,
  bool enabled = true,
}) => SandboxPolicy(
  workspace,
  enabled: enabled,
  privatePaths: [configPath, storePath],
);

const expertAuthorizationNotice =
    'Expert authorization changed. Use /resolve-expert or /return.';

class AgentController {
  final Settings config;
  final ExecOptions? execution;
  final HarnessEngine? engine;
  late final HarnessEngine _localEngine = HarnessEngine(
    taskDirectory: Directory(canonicalStorePath(config.store)),
  );
  bool _openedLocalTasks = false;
  Orchestrator? get taskRuntime {
    if (member != null || Platform.isWindows || connectSession != null)
      return null;
    try {
      if (engine != null) return engine!.orchestrator;
      final runtime = _localEngine.orchestrator;
      _openedLocalTasks = runtime != null;
      return runtime;
    } on SessionBusy {
      // An explicitly standalone invocation can still run normal tools while
      // the daemon owns the shared task ledger.
      return null;
    }
  }

  final ConnectSession? connectSession;
  RemoteSession? _remote;
  Object? _remotePrompt;
  String? _remoteRequestId, _submittingRequestId;
  Cancellation? _submittingCancellation;
  void Function()? _removeRemoteCancel;

  Future<void> get attached => _remote?.ready ?? Future.value();

  Future<List<Json>> listTasks() async =>
      (await _taskCommand('task.list') as List).cast<Json>();

  Future<List<Json>> listTeamWork() async =>
      (await _taskCommand('task.team') as List).cast<Json>();

  Future<void> cancelTask(String id) async {
    await _taskCommand('task.cancel', {'taskId': id});
  }

  Future<dynamic> _taskCommand(String method, [Json params = const {}]) async {
    final bound = session;
    if (bound == null) {
      throw FormatException(l('No session yet.', '当前没有会话。'));
    }
    if (connectSession != null) {
      if (_remote == null) _attachRemote(bound);
      return _remote!.call(method, params);
    }
    final tasks = taskRuntime;
    if (tasks == null) {
      throw FormatException(l('Task ledger unavailable.', '任务记录不可用。'));
    }
    final owner = p.basename(bound.directory.path);
    return switch (method) {
      'task.list' => tasks.listSession(owner),
      'task.team' => await tasks.teamStatus(owner),
      _ => await tasks.cancel(owner, params['taskId'] as String),
    };
  }

  final Directory workspace;
  SessionStore get store => SessionStore(
    member == null ? config.store : scopedAgentDirectory('agent-sessions'),
  );

  Directory scopedAgentDirectory(String directory, [Json? scope]) {
    config.store.createSync(recursive: true);
    return Directory(
      Workspace(
        config.store,
      ).resolve('$directory/${digest(scope ?? member!.identity)}'),
    );
  }

  late LocalCapabilities capabilities;
  AgentBinding? member;
  final SandboxVerification Function(SandboxPolicy)? sandboxVerifier;
  late bool sandboxEnabled = config.sandboxEnabled;
  SandboxVerification? _sandbox;
  SandboxVerification get sandbox =>
      _sandbox ??= (sandboxVerifier ?? SandboxVerification.detect)(
        controllerSandboxPolicy(
          workspace.path,
          enabled: sandboxEnabled,
          configPath: config.file.path,
          storePath: config.store.path,
        ),
      );

  ({bool enabled, bool available, String mechanism})? _remoteSandbox;
  bool _reportedSandboxFallback = false;

  ({bool enabled, bool available, String mechanism}) get _sandboxState {
    if (_remoteSandbox case final state?) return state;
    final verification = sandbox;
    return (
      enabled: verification.policy.enabled,
      available: verification.verified,
      mechanism: verification.backend.mechanism,
    );
  }

  bool get sandboxAvailable => _sandboxState.available;

  void toggleSandbox() {
    sandboxEnabled = !(_remoteSandbox?.enabled ?? sandboxEnabled);
    _sandbox = null;
    _remoteSandbox = null;
    line(_sandboxTransitionNotice() ?? sandboxStatus);
  }

  String? _sandboxTransitionNotice() {
    final (:enabled, :available, mechanism: _) = _sandboxState;
    final fallback = enabled && !available;
    final enteringFallback = fallback && !_reportedSandboxFallback;
    _reportedSandboxFallback = fallback;
    return enteringFallback
        ? l(sandboxUnavailableNotice, '系统沙箱不可用，继续运行。')
        : null;
  }

  String get sandboxStatus => switch (_sandboxState) {
    (enabled: false, available: _, mechanism: _) => l(
      'OS sandbox: disabled',
      '系统沙箱：已禁用',
    ),
    (enabled: true, available: false, mechanism: _) => l(
      'OS sandbox: unavailable',
      '系统沙箱：不可用',
    ),
    (:final mechanism, enabled: true, available: true) => l(
      'OS sandbox: $mechanism',
      '系统沙箱：$mechanism',
    ),
  };

  void _updateRemoteSandbox(Object? value) {
    if (value case {
      'enabled': final bool enabled,
      'available': final bool available,
      'mechanism': final String mechanism,
    }) {
      _remoteSandbox = (
        enabled: enabled,
        available: available,
        mechanism: mechanism,
      );
      if (_sandboxTransitionNotice() case final warning?) line(warning);
    }
  }

  DurableSession? session;
  late Json profile;
  late String _permissionMode;
  String get permissionMode => _permissionMode;
  set permissionMode(String value) {
    final agent = member;
    if (agent != null &&
        permissionModeRank(config.defaultPermissionMode) <
            permissionModeRank(value)) {
      value = config.defaultPermissionMode;
    }
    final next = agent?.capMode(value) ?? value;
    if (_executingExpert != null &&
        permissionModeRank(next) < permissionModeRank(_permissionMode)) {
      active?.cancel();
    }
    _permissionMode = next;
  }

  ModelClient? client;
  Cancellation? active;
  Cancellation? get interruptibleTurn => active ?? _submittingCancellation;
  String? lastTurnStatus;
  bool exiting = false;
  bool deferredPause = false;

  /// The screen setup flows such as `/connect` talk to.
  SetupUi Function()? setupUi;
  Future<int> Function(Future<int> Function())? runEditor;

  /// Set by `--resume` in the TUI, which opens the session list at startup.
  bool resumePicker = false;

  /// Nothing is configured yet: the full-screen UI opens with first-run
  /// setup, running the offline demo underneath until a model is chosen.
  bool setupPending = false;

  /// First-run setup was left with Esc, so nothing was saved.
  bool setupCancelled = false;

  /// Shown under the welcome card in the TUI, which replaces startup lines.
  String? startupNote;

  late final catalog = Catalog(config);
  ProjectMemory get projectMemory => ProjectMemory(
    member == null ? config.store : scopedAgentDirectory('agent-memory'),
    projectRoot(workspace),
  );
  String? _memoryText;
  String? _modelInstructions;
  late final ProjectNotes? notes = ProjectNotes.find(workspace);
  Lang get l => config.lang;
  bool get demo =>
      profile['provider'] == 'scripted' && profile['model'] == 'demo';

  late AgentView view;
  List<String> pendingImagePaths = const [];
  get _hooks => member != null || permissionMode == 'plan'
      ? null
      : configuredHooks(
          config: config,
          workspace: workspace,
          sandbox: sandbox,
          diagnostic: line,
          redact: redactApprovalValue,
          knownScalar: isApprovalCredentialScalar,
        );
  AgentController(
    this.config,
    Directory workspace, {
    this.execution,
    this.engine,
    this.connectSession,
    this.sandboxVerifier,
  }) : workspace = Directory(workspace.resolveSymbolicLinksSync()) {
    _loadCapabilities();
    member = _bindMember(sources: capabilities);
    // Session identity requires the canonical path to be recorded verbatim.
    if (config.redact(this.workspace.path) != this.workspace.path) {
      throw const FormatException(
        'The workspace path contains a credential. Choose a workspace path without it.',
      );
    }
  }

  void _loadCapabilities() {
    capabilities = workspaceLocalCapabilities(
      config,
      this.workspace.path,
      discoverSkills: true,
    );
  }

  AgentBinding? _bindMember({
    String? name,
    bool expert = false,
    required LocalCapabilities sources,
  }) {
    return configuredAgent(
      config,
      workspace.path,
      selection: name,
      expert: expert,
      memorySource: (scope) {
        final memory = ProjectMemory(
          scopedAgentDirectory('agent-memory', scope),
          projectRoot(workspace),
        ).read();
        return memory == null ? null : _redactMemory(memory, sources);
      },
      modelFactory: (definition, memory) {
        final chosen = _memberProfile(definition, expert: expert);
        chosen['instructions'] = appendProjectMemory(
          definition.instructions,
          memory,
        );
        return catalog.build(chosen);
      },
    );
  }

  Json _memberProfile(AgentDefinition definition, {bool expert = false}) =>
      resolveModelSelection(config, catalog, definition.model, expert: expert)
        ..remove('instructionsFile')
        ..['instructions'] = definition.instructions
        ..addAll({
          if (definition.thinkingLevel case final level?)
            'thinkingLevel': level,
        });

  String _redactMemory(String text, LocalCapabilities sources) =>
      sources.secrets.fold<String>(
        config.redact(text),
        (value, secret) => value.replaceAll(secret, redactedCredential),
      );

  Future<void>? _revokedRelease;
  bool _authorityRevoked = false;
  Timer? _authorityWatch;
  void Function()? onMemberRevoked;
  final _memberAttachments = <String, List<String>>{};

  void _watchAuthority() {
    _authorityWatch?.cancel();
    if (member != null) {
      _authorityWatch = Timer.periodic(
        const Duration(milliseconds: 250),
        (_) => _memberAuthorized(),
      );
    }
  }

  AgentAuthorityChanged? _memberRevocation;
  Object? _reportedReleaseError;
  bool reportedReleaseError(Object error) =>
      identical(error, _reportedReleaseError);
  String? get memberRevocationDiagnostic => _memberRevocation?.diagnostic;

  bool _memberAuthorized() {
    if (_authorityRevoked) return false;
    try {
      member?.checkAuthority();
      return true;
    } on AgentAuthorityChanged catch (error) {
      _memberRevocation = error;
      _authorityRevoked = true;
      _authorityWatch?.cancel();
      _memoryText = null;
      client = null;
      pendingImagePaths = const [];
      active?.cancel();
      final bound = session;
      _retireTeamAuthority();
      session = null;
      final sources = capabilities;
      _stopExpertWatch();
      final expertSources = _expertSources;
      _expertSources = null;
      scheduleMicrotask(() {
        if (_authorityRevoked) onMemberRevoked?.call();
      });
      _revokedRelease = Future<void>(() async {
        try {
          await bound?.close();
        } finally {
          try {
            await sources.close();
          } finally {
            await expertSources?.close();
          }
        }
      });
      // A synchronous paint cannot await cleanup. Command and turn entry
      // points join the same future and report any cleanup failure.
      unawaited(
        _revokedRelease!.then<void>(
          (_) {},
          onError: (Object error) {
            _reportedReleaseError = error;
            line('Agent cleanup failed: ${config.redact(error.toString())}');
          },
        ),
      );
      return false;
    }
  }

  bool get memberAuthorized => _memberAuthorized();
  bool get memberRevoked => _authorityRevoked;

  Future<void> requireMemberAuthority() async {
    if (_memberAuthorized()) return;
    await _revokedRelease;
    throw _memberRevocation ?? const AgentAuthorityChanged();
  }

  String redactApprovalValue(String value) =>
      capabilities.secrets.any(value.contains) ||
          session?.hasInputCredential(value) == true
      ? '[redacted]'
      : config.redact(value);

  bool isApprovalCredentialScalar(Object? value) =>
      session?.hasInputCredentialScalar(value) == true ||
      matchesCredentialScalar(value, [
        ...config.secrets,
        ...capabilities.secrets,
      ]);

  bool canRecallPrompt(String text) =>
      !RegExp(
        r'^/mcp\s+"?add(?:["\s]|$)',
        caseSensitive: false,
      ).hasMatch(text.trimLeft()) &&
      !isCredentialText(text) &&
      redactApprovalValue(text) == text &&
      (profile['provider'] != 'scripted' ||
          redactScriptedMcpInput(
                text,
                (_) {},
                (value) => redactApprovalValue(value) != value,
                knownScalar: isApprovalCredentialScalar,
              ) ==
              text);

  InputPolicySource offlineInputPolicy() {
    final settings = InputSettingsSnapshot.read(config.file, workspace.path);
    final document = settings.document;
    final environment = Map<String, String>.unmodifiable(env);
    final current = LocalCapabilities(
      workspaceCapabilities(document, workspace.path),
      environment: environment,
    );
    // Startup sources and connection keys can still be in use after edits to
    // the file. Include their declarations without rereading the settings.
    final startup = LocalCapabilities(
      capabilities.configuration,
      environment: environment,
    );
    final savedConnections = document['connections'];
    if (savedConnections != null && savedConnections is! Json) {
      throw const FormatException();
    }
    return (
      settings: settings,
      environmentNames: {
        ...startup.credentialEnvironment,
        ...current.credentialEnvironment,
        for (final connection in [
          ...config.connections.values,
          ...(savedConnections as Json? ?? const {}).values,
        ])
          if (connection case {'apiKeyEnv': final String name}) name,
      },
      environment: environment,
      credentials: {...config.secrets, ...startup.secrets},
    );
  }

  Map<String, String> get env => config.host.environment;
  List<Json> get rows =>
      _memberAuthorized() ? session?.transcript.events ?? [] : [];
  void write(String text) => view.notice(text);
  void line(String s) => write('$s\n');
  String get modelName =>
      "${profile['connection'] ?? profile['provider']}/${profile['model']}";
  UsageModel get selectedUsageModel => usageModel(profile);
  UsageRate get usageRate =>
      (model: selectedUsageModel, prices: profile['prices']);
  List<Directory> get sessions => !_memberAuthorized()
      ? []
      : store.list().where((dir) {
          final header = Session.header(dir);
          if (header?['workspace'] != workspace.path) return false;
          final saved = header?['agent'];
          final selected = member?.identity;
          if (saved == null || selected == null) return saved == selected;
          if (digest(saved) != digest(selected)) return false;
          return !Session.history(
            dir,
          ).any((row) => row['type'] == 'agentArchived');
        }).toList();
  DurableSession bind(
    Directory d, {
    String Function(String)? journalRedactor,
    InputPolicySource Function()? readOfflineInputPolicy,
  }) {
    if (!_memberAuthorized())
      throw _memberRevocation ?? const AgentAuthorityChanged();
    final header = Session.header(d);
    AgentBinding.verify(
      member == null
          ? [if (header != null) header]
          : Session.history(d).toList(),
      member,
    );
    deferredPause = false;
    final bound = session = DurableSession(
      d,
      engine: execution == null ? engine : null,
      store: store,
      effectDirectory: config.store,
      agent: member,
      suppliedWorkspace: workspace,
      redactJournal: journalRedactor ?? config.redact,
      offlineInputPolicy: readOfflineInputPolicy ?? offlineInputPolicy,
    );
    _setExpertOwner(_handoff(bound).fileOwnershipDetails);
    _attachRemote(bound);
    return bound;
  }

  DurableSession ensure({({String id, int occurrence})? schedule}) =>
      session ??
      bind(store.create(workspace, schedule: schedule, agent: member));

  void Function()? _releaseTeamAuthority;

  void _retireTeamAuthority() {
    _releaseTeamAuthority?.call();
    _releaseTeamAuthority = null;
  }

  static Iterable<TaskRole> Function() _teamRolesLoader(Settings current) {
    final flags = Map<String, String>.unmodifiable(current.flags);
    final source = current.host;
    final host = HarnessHost(
      IoTerminal(),
      source.os,
      Map.unmodifiable(source.environment),
      source.cwd,
    );
    return () {
      final fresh = Settings(host, flags);
      if (!fresh.hasConfigSnapshot) {
        throw StateError('Team configuration unavailable');
      }
      return Catalog(fresh).resolveSubagentRoles();
    };
  }

  Future<void> closeSession() async {
    _detachRemote();
    _stopExpertWatch();
    try {
      await session?.close();
    } finally {
      _retireTeamAuthority();
      session = null;
      _setExpertOwner(null);
      await _closeExpertConnections();
    }
    if (member != null && !_authorityRevoked) {
      await capabilities.close();
      _loadCapabilities();
    }
    _remoteSandbox = null;
    _reportedSandboxFallback = false;
  }

  Future<void> close() async {
    _authorityWatch?.cancel();
    try {
      await closeSession();
    } finally {
      try {
        await _revokedRelease;
        await capabilities.close();
      } finally {
        if (_openedLocalTasks) await _localEngine.close();
      }
    }
  }

  Future<void> switchSession(Directory directory) async {
    if (session?.directory.path == directory.path) return;
    await closeSession();
    bind(directory);
    await attached;
    recoveryNotice();
  }

  /// The connection the active model is called through, if any.
  String? get using => profile['connection'] ?? profile['provider'];

  /// Resolves [spec] to session settings: `scripted`, an alias, a
  /// `connection/model` pair, or a bare model ID. At startup a bare ID uses
  /// the default model's connection, as before; later it is matched
  /// against the known models, and an ID nothing knows is used as a custom
  /// ID on the current connection.
  void select(String spec, {bool startup = false}) {
    if (member != null && !startup) {
      throw const FormatException(
        'Start a new agent to choose a different model.',
      );
    }
    if (member case final agent?) {
      final chosen = _memberProfile(agent.definition);
      final prepared =
          catalog.keyFor(chosen) == null ||
              (startup && !config.expertRoutes.isEmpty)
          ? null
          : agent.prepareModel();
      profile = chosen;
      client = prepared?.client;
      _memoryText = prepared?.memory;
      return;
    }
    final chosen = resolveModelSelection(
      config,
      catalog,
      spec,
      current: startup ? null : profile,
    );
    if (chosen['instructionsFile'] != null)
      chosen['instructionsFile'] = config.paths.absolute(
        chosen['instructionsFile'],
      );
    ModelClient? next;
    if (!startup ||
        (config.expertRoutes.isEmpty && catalog.keyFor(chosen) != null))
      next = catalog.build(chosen);
    _modelInstructions = next is WireClient ? next.instructions : null;
    if (next is WireClient)
      next.instructions = instructions(_modelInstructions);
    profile = chosen;
    client = next;
  }

  /// The favorite after the current model, or before it when [step] is -1,
  /// for Ctrl+P and Shift+Ctrl+P.
  String? nextFavorite([int step = 1]) {
    if (member != null) return null;
    final list = config.favorites;
    if (list.isEmpty) return null;
    final current = profile['profile'] ?? modelName;
    final i = list.indexOf(current);
    if (i < 0) return step > 0 ? list.first : list.last;
    return list[(i + step) % list.length];
  }

  /// The profile's instructions file, or a short default brief, followed by
  /// the project's AGENTS.md or CLAUDE.md when the workspace has one. The
  /// brief adds no workflow of its own, so approvals come up as often as
  /// they did without it.
  String instructions(String? configured) {
    if (member case final agent?) {
      return appendProjectMemory(agent.definition.instructions, _memoryText)!;
    }
    final parts = <String>[
      configured ??
          'You are harness, a coding agent working in the user\'s terminal. '
              'Reply in the language the user writes in. Be concise and use '
              'Markdown.',
      if (notes != null)
        'Project instructions from ${notes!.name}:\n\n${notes!.text}',
    ];
    return appendProjectMemory(parts.join('\n\n'), _memoryText)!;
  }

  void loadProjectMemory() {
    if (member case final agent?) {
      final prepared = catalog.keyFor(profile) == null
          ? null
          : agent.prepareModel();
      _memoryText = prepared?.memory;
      client = prepared?.client;
      return;
    }
    _memoryText = null;
    try {
      final text = projectMemory.read();
      if (text != null) {
        _memoryText = capabilities.secrets.fold<String>(
          config.redact(text),
          (value, secret) => value.replaceAll(secret, redactedCredential),
        );
      }
    } finally {
      if (client case final WireClient wire) {
        wire.instructions = instructions(_modelInstructions);
      }
    }
  }

  Directory findSession(String id) {
    final matches = sessions
        .where((d) => p.basename(d.path).startsWith(id))
        .toList();
    if (matches.isEmpty && member == null) {
      final other = store
          .list()
          .where((d) => p.basename(d.path) == id)
          .firstOrNull;
      if (other != null) {
        final path = Transcript.fold(Session.history(other)).workspace;
        throw FormatException(
          'Session $id belongs to workspace $path. Run harness there, or pass --workspace $path.',
        );
      }
    }
    if (matches.length != 1)
      throw FormatException(
        matches.isEmpty
            ? 'Unknown session $id.'
            : 'Ambiguous session: ${matches.map((d) => p.basename(d.path)).join(', ')}',
      );
    return matches.single;
  }

  void recoveryNotice() {
    final state = session?.transcript;
    if (state == null ||
        state.pause != null ||
        SessionWriter.active(session!.directory))
      return;
    final interrupted = state.unfinished.lastOrNull;
    if (interrupted != null)
      line(
        "Turn ${interrupted['runId']} was interrupted; its recovery is recorded on the next message.",
      );
  }

  void initialize({bool banner = true, bool sessionNotices = true}) {
    member?.checkAuthority();
    final flags = config.flags;
    for (final warning in config.warnings) line(warning);
    final spec = configuredModelSpec(config);
    if (spec == null) throw FormatException(noModelMessage(l));
    if (member == null) {
      try {
        loadProjectMemory();
      } on FormatException catch (e) {
        line(e.message);
      }
    }
    select(spec, startup: true);
    _watchAuthority();
    permissionMode = parsePermissionMode(
      flags['--permission-mode'] ?? profile['permissionMode'],
    );

    if (flags['--session'] != null) {
      bind(findSession(flags['--session']!));
      recoveryNotice();
    } else if (flags.containsKey('--resume') && !banner) {
      resumePicker = sessions.isNotEmpty;
      if (!resumePicker)
        startupNote = l(
          'No previous session for this workspace; starting a new one.',
          '这个目录还没有历史会话，已开始新会话。',
        );
    } else if (flags.containsKey('--resume') ||
        flags.containsKey('--continue')) {
      if (sessions.isEmpty) {
        line('No previous session for this workspace; starting a new one.');
      } else {
        bind(sessions.first);
        recoveryNotice();
      }
    }
    if (sessionNotices && (execution != null || !banner)) {
      if (_sandboxTransitionNotice() case final warning?) line(warning);
    }
    if (execution != null) return;
    if (banner) {
      final owner = ownerStatus;
      line(
        'harness $harnessVersion\n  workspace  ${workspace.path}\n  session    ${session == null ? 'new session' : 'resumed session ${p.basename(session!.directory.path)} (${logicalTurns} turns)'}\n  owner      ${owner.member ?? 'primary'}\n  model      ${owner.model}\n  permissions ${owner.mode}\n  store      ${store.directory.path}\n  note       ${_sandboxTransitionNotice() ?? sandboxStatus}\nType a message, or /help.',
      );
      if (owner.expert || member != null) line(memberStatus);
      if (owner.missingKey) line(catalog.keyRequired(owner.connection));
    }
    if (!sessionNotices) return;
    for (final d in sessions) {
      final state = Transcript.fold(Session.history(d));
      if (state.pause != null && session?.directory.path != d.path)
        line(
          'Session ${p.basename(d.path)} has a paused turn (${state.pause!['reason']}). Type /resume ${p.basename(d.path)} to continue it.',
        );
      for (final call in state.unresolved)
        line(
          'Interrupted ${call['name']}. Open session ${p.basename(d.path)} and resolve it with /resolve ${call['toolCallId']}.',
        );
    }
  }

  Json get description => _describeModel(profile, client);

  Json _describeModel(Json settings, ModelClient? selected) => {
    'mode': settings['provider'] == 'scripted' ? 'scripted' : 'live',
    'provider': settings['provider'],
    'model': settings['model'],
    'profile': settings['profile'],
    if (settings['connection'] != null) 'connection': settings['connection'],
    'adapter': selected?.adapter,
    'apiKeyVariable': settings['apiKeyEnv'],
    'stream': settings['stream'],
    'contextWindow': settings['contextWindow'] ?? 128000,
    'contextCompactionRatio': settings['contextCompactionRatio'] ?? 0.8,
    'maxOutputTokens': settings['maxOutputTokens'] ?? 8192,
    if (settings['baseUrl'] != null) ...{
      'endpointOrigin': Uri.parse(settings['baseUrl']).origin,
      'endpointKind': Connection(
        name: '',
        protocol: settings['provider'],
        baseUrl: settings['baseUrl'],
        apiKeyEnv: null,
        stream: false,
      ).kind,
    },
  };
  Future<void> switchMember(String name) async {
    if (connectSession != null) {
      throw const FormatException(
        'Start with --agent NAME or --standalone to select an agent.',
      );
    }
    if (interruptibleTurn != null) {
      throw const FormatException(
        'Stop the active turn before switching agents.',
      );
    }
    final sources = workspaceLocalCapabilities(
      config,
      workspace.path,
      discoverSkills: true,
    );
    final AgentBinding next;
    final Json chosen;
    final ModelClient model;
    final String mode;
    final String? memory;
    try {
      next = _bindMember(name: name, sources: sources)!;
      chosen = _memberProfile(next.definition);
      mode = parsePermissionMode(
        config.flags['--permission-mode'] ?? chosen['permissionMode'],
      );
      final prepared = next.prepareModel();
      memory = prepared.memory;
      model = prepared.client;
      next.checkAuthority();
    } catch (_) {
      await sources.close();
      rethrow;
    }

    await _releaseExpertSources();
    final previousSession = session;
    final previousSources = capabilities;
    final release = _revokedRelease;
    final previousScope = digest({'agent': member?.identity});
    _memberAttachments[previousScope] = pendingImagePaths;
    pendingImagePaths =
        _memberAttachments.remove(digest({'agent': next.identity})) ?? const [];
    member = next;
    capabilities = sources;
    config.flags['--agent'] = name;
    _authorityRevoked = false;
    _memberRevocation = null;
    _revokedRelease = null;
    _retireTeamAuthority();
    session = null;
    _setExpertOwner(null);
    deferredPause = false;
    profile = chosen;
    client = model;
    _modelInstructions = null;
    _memoryText = memory;
    permissionMode = mode;
    _watchAuthority();
    try {
      await release;
      await previousSession?.close();
    } finally {
      await previousSources.close();
    }
  }

  Future<void> archiveMember() async {
    await requireMemberAuthority();
    final current = session;
    if (member == null || current == null || interruptibleTurn != null) {
      throw const FormatException('Open an idle agent session to archive it.');
    }
    await current.archiveAgent();
    await closeSession();
  }

  bool commandAvailable(String name) {
    if (name == '/resume-expert' &&
        (expertOwner == null || _expertAuthorizationChanged)) {
      return false;
    }
    return member == null ||
        !const {
          '/model',
          '/connect',
          '/provider',
          '/sandbox',
          '/branch',
        }.contains(name);
  }

  ExpertHandoff _handoff(
    DurableSession primary, [
    LocalCapabilities Function()? isolatedSources,
  ]) => ExpertHandoff.file(
    primary,
    config.expertRoutes,
    (name) => _bindMember(
      name: name,
      expert: true,
      sources: isolatedSources?.call() ?? capabilities,
    )!,
  );

  ExpertOwnership? _expertOwnership;
  Json? _expertDisplayProfile;
  bool _expertAuthorizationChanged = false;

  void _setExpertOwner(
    ExpertOwnership? ownership, {
    AgentBinding? prepared,
    Json? settings,
  }) {
    if (_expertOwnership == ownership && prepared == null) return;
    final sameAuthority =
        _expertOwnership?.name == ownership?.name &&
        _expertOwnership?.revision == ownership?.revision;
    _expertOwnership = ownership;
    if (sameAuthority && prepared == null && ownership != null) return;
    _stopExpertWatch();
    _expertDisplayProfile = null;
    _expertAuthorizationChanged = false;
    if (ownership == null) return;
    try {
      final binding =
          prepared ??
          _bindMember(
            name: ownership.name,
            expert: true,
            sources: capabilities,
          )!;
      if (binding.identity['revision'] != ownership.revision) {
        throw const AgentAuthorityChanged();
      }
      binding.checkAuthority();
      _expertDisplayProfile =
          settings ?? _memberProfile(binding.definition, expert: true);
      _retainExpertAuthority(binding);
    } on FormatException {
      _expertAuthorizationChanged = true;
    }
  }

  String? get expertOwner => session == null ? null : _expertOwnership?.name;

  String get effectivePermissionMode {
    if (expertOwner != null && _expertAuthorizationChanged) return 'revoked';
    final live = _executingExpert?.agent;
    if (live != null) return live.capMode(permissionMode);
    if (expertOwner case final name?) {
      final recorded =
          _expertOwnership?.permissionMode ??
          config.agents[name]?.permissionMode ??
          'plan';
      return permissionModeRank(recorded) < permissionModeRank(permissionMode)
          ? recorded
          : permissionMode;
    }
    return permissionMode;
  }

  ({
    String? member,
    String model,
    Json? settings,
    String mode,
    bool missingKey,
    String? connection,
    bool expert,
    bool authorizationChanged,
  })
  get ownerStatus {
    final expert = expertOwner;
    final changed = expert != null
        ? _expertAuthorizationChanged
        : memberRevoked;
    final settings = changed
        ? null
        : (expert == null ? profile : _expertDisplayProfile);
    final connection = settings?['connection'] as String?;
    final model = settings == null
        ? 'Unavailable'
        : "${connection ?? settings['provider']}/${settings['model']}";
    return (
      member: expert ?? member?.definition.name,
      model: model,
      settings: settings,
      mode: changed ? 'revoked' : effectivePermissionMode,
      missingKey: settings != null && catalog.keyFor(settings) == null,
      connection: connection,
      expert: expert != null,
      authorizationChanged: changed,
    );
  }

  Iterable<Json> get logicalUsageRows sync* {
    if (!_memberAuthorized()) return;
    if (session case final primary?) {
      yield* primary.transcript.events;
      yield* _handoff(primary).fileUsageRows();
    }
  }

  int get logicalTurns =>
      logicalUsageRows.where((row) => row['type'] == 'runStarted').length;

  ({int turns, UsageTotals usage}) get logicalSummary {
    final evidence = logicalUsageRows.toList();
    return (
      turns: evidence.where((row) => row['type'] == 'runStarted').length,
      usage: UsageTotals(modelUsage(evidence)),
    );
  }

  Future<void> showExpertEffects() async {
    final primary = session;
    final pending = primary == null
        ? const <PendingExpertEffect>[]
        : await _handoff(primary).pendingEffects();
    if (pending.isEmpty) {
      line('No unresolved expert effects.');
      return;
    }
    for (final effect in pending) {
      line('${effect.call}  ${effect.capability}  ${effect.sideEffect.name}');
      line(
        'Verify the external outcome, then use /resolve-expert ${effect.call} RECEIPT.',
      );
    }
  }

  LocalCapabilities? _expertSources;
  Future<void>? _expertConnectionsClosing;
  AgentBinding? _expertAuthority;
  Timer? _expertWatch;

  LocalCapabilities _openExpertSources() => _expertSources ??=
      workspaceLocalCapabilities(config, workspace.path, discoverSkills: true);

  void _retainExpertAuthority(AgentBinding binding) {
    _expertAuthority = binding;
    _expertWatch ??= Timer.periodic(const Duration(milliseconds: 250), (_) {
      try {
        _expertAuthority?.checkAuthority();
      } on AgentAuthorityChanged {
        _markExpertRevoked();
        // Effects still in flight must finish their normal cancellation audit.
        if (_executingExpert == null) {
          unawaited(
            _closeExpertConnections().catchError((Object error) {
              line('Could not close expert connections: $error');
            }),
          );
        }
      }
    });
  }

  void _markExpertRevoked() {
    _stopExpertWatch();
    final changed = _expertAuthorizationChanged;
    _expertAuthorizationChanged = true;
    active?.cancel();
    if (!changed) {
      line(expertAuthorizationNotice);
    }
  }

  void _stopExpertWatch() {
    _expertWatch?.cancel();
    _expertWatch = null;
    _expertAuthority = null;
  }

  Future<void> _closeExpertConnections() {
    final sources = _expertSources;
    final previous = _expertConnectionsClosing;
    if (sources == null) return previous ?? Future<void>.value();
    _expertSources = null;

    // Return and shutdown also join cleanup already started by the timer.
    Future<void> close() async {
      try {
        await sources.close();
      } finally {
        await previous;
      }
    }

    late final Future<void> closing;
    closing = close().whenComplete(() {
      if (identical(_expertConnectionsClosing, closing)) {
        _expertConnectionsClosing = null;
      }
    });
    return _expertConnectionsClosing = closing;
  }

  Future<void> _releaseExpertSources() {
    _stopExpertWatch();
    return _closeExpertConnections();
  }

  DurableSession? _executingExpert;
  Transcript? lastTurnTranscript;

  Future<void> returnFromExpert() async {
    final primary = session;
    if (primary == null || expertOwner == null) {
      throw const FormatException('No expert owns this conversation.');
    }
    if (interruptibleTurn != null) {
      throw const FormatException('Stop the active turn before returning.');
    }
    await _handoff(primary).returnToPrimary();
    _setExpertOwner(null);
    await _closeExpertConnections();
    line('Owner: ${member?.definition.name ?? 'primary'}');
  }

  String get memberStatus {
    if (expertOwner case final name?) {
      final status = ownerStatus;
      return 'Owner: $name · ${status.mode} · /return · '
          '${status.authorizationChanged ? '' : '/resume-expert · '}/resolve-expert';
    }
    final agent = member?.definition;
    if (agent == null) return 'Owner: primary';
    String names(Set<String> values) =>
        values.isEmpty ? 'none' : (values.toList()..sort()).join(', ');
    return [
      'Agent: ${agent.name}',
      'Tools: ${names(agent.tools)}',
      'Skills: ${names(agent.skills)}',
      'MCP: ${names(agent.mcp)}',
      'Session: ${session == null ? 'new' : p.basename(session!.directory.path)}',
    ].join('\n');
  }

  String get memberDetails => expertOwner == null
      ? memberStatus
      : '$memberStatus\nModel: ${ownerStatus.model}';

  PolicyOptions get policy =>
      _policyFor(scope: member, sources: capabilities, model: description);

  PolicyOptions _policyFor({
    required AgentBinding? scope,
    required LocalCapabilities sources,
    required Json model,
  }) => PolicyOptions(
    agent: scope,
    permissionMode: permissionMode,
    sandbox: sandbox,
    policyHome: scope == null
        ? null
        : Directory(p.join(config.store.path, 'policy')),
    privatePaths: [config.file.path, if (scope != null) config.store.path],
    capabilities: sources.tools,
    decideWithReason: execution == null ? view.approve : null,
    filterOutput: config.secrets.isEmpty
        ? null
        : (stream) => redactCommandOutput(stream, config.secrets),
    model: model,
    passEnv: Set<String>.from(config.data['policy']?['passEnv'] ?? []),
    block: Set<String>.from(config.data['policy']?['block'] ?? []),
  );
  Iterable<Json> _turnUsageRows(String turn) =>
      rows.where((e) => e['runId'] == turn && e['standalone'] != true);

  UsageTotals reportedUsage([String? turn]) => UsageTotals(
    modelUsage(turn == null ? logicalUsageRows : _turnUsageRows(turn)),
  );

  (int, int) usage([String? turn]) {
    final totals = reportedUsage(turn);
    return (totals[UsageCounter.input] ?? 0, totals[UsageCounter.output] ?? 0);
  }

  void showUsageFooter(Iterable<Json> evidence, {UsageRate? rate}) {
    if (usageFooter(modelUsage(evidence), l, rate ?? usageRate)
        case final String footer) {
      view.usageFooter(footer);
    }
  }

  void showTurnUsageFooter(String turn, {UsageRate? rate}) =>
      showUsageFooter(_turnUsageRows(turn), rate: rate);

  Future<void> showSessionUsage() async {
    final s = session;
    final selection = selectedUsageModel;
    final selected = modelLabel(selection, l);
    if (s == null) {
      view.usageReport(
        '${l('No session yet.', '还没有会话。')}\n${l('Current model', '当前模型')}  $selected',
      );
      return;
    }
    final evidence = modelUsage(logicalUsageRows);
    final groups = usageByModel(evidence);
    final showModels =
        groups.length > 1 ||
        groups.keys.any(
          (group) => group.configured != selection || group.response != null,
        );
    final totals = UsageTotals(evidence);
    final current = await s.inspectContext(
      profile['contextWindow'] ?? 128000,
      profile['maxOutputTokens'] ?? 8192,
      policy,
      summarizer: client,
    );
    final estimate = current['estimate'];
    final context = RequestContext(
      estimate['total'],
      estimate['window'],
      'heuristic',
    );
    view.usageReport(
      [
        '${l('Session usage', '会话用量')}  ${p.basename(s.directory.path)}',
        '${l('Current model', '当前模型')}  $selected',
        '${l('Current context', '当前上下文')}  ${context.label(l)}',
        '${l('Reported totals', '已报告用量')}  ${totals.label(l, details: true)}',
        if (showModels)
          for (final group in groups.entries)
            '  ${usageModelLabel(group.key, l)}  ${UsageTotals(group.value).label(l, details: true)}',
        if (totals[UsageCounter.input] != null ||
            totals[UsageCounter.output] != null)
          l(
            '— unavailable · ≥ some attempts omitted this count',
            '— 无数据 · ≥ 部分请求未报告此项',
          ),
      ].join('\n'),
    );
  }

  Future<void> steer(String message) async {
    final s = _executingExpert ?? session;
    if (s == null || active == null || active!.cancelled) {
      throw StateError('No active turn to steer');
    }
    if (_remote case final remote?) {
      await remote.call('session.steer', {'text': message});
    } else {
      s.steer(message);
    }
  }

  Future<TurnOutcome> turn(
    String message, {
    String? requestId,
    List<ImageContent> attachments = const [],
    bool strictLimits = false,
    bool pauseOnUnansweredQuestion = true,
    Cancellation? cancellation,
    void Function(String requestId, Cancellation token)? onTurnStarted,
    String Function(String)? validateAnswer,
    Json? taskResumeContext,
    bool Function()? detaching,
    int? expectedPauseSequence,
    bool resume = false,
    int? addTokens,
    int? addCost,
  }) async {
    await requireMemberAuthority();
    lastTurnStatus = null;
    lastTurnTranscript = null;
    final id = requestId ?? newId();
    if (connectSession != null) {
      final bound = ensure();
      if (_remote == null) _attachRemote(bound);
      return _remoteTurn(
        message,
        id,
        cancellation,
        resume: resume,
        addTokens: addTokens,
        addCost: addCost,
      );
    }
    final cliBudget = execution?.budgetMicros;
    var s = ensure();
    var rate = usageRate;
    var turnConnection = using;
    final token = active = cancellation ?? Cancellation();
    var streamed = false, detachedExternal = false;
    late TurnOutcome outcome;
    ({String text, String evidence, String requestId})? queued;
    try {
      onTurnStarted?.call(id, token);
      final images = <ImageContent>[...attachments];
      if (!resume) {
        for (final path in pendingImagePaths) {
          try {
            images.add(
              await ImageContent.fromFile(File(config.paths.absolute(path))),
            );
          } on FormatException {
            throw FormatException(
              l(
                'Use a PNG, JPEG, GIF or WebP image up to 5 MiB.',
                '请使用不超过 5 MiB 的 PNG、JPEG、GIF 或 WebP 图像。',
              ),
            );
          } on FileSystemException {
            throw FormatException(
              l('Could not read the image file.', '无法读取图像文件。'),
            );
          }
        }
      }
      void showDelta(Json event) {
        view.delta(event['text']);
        streamed = true;
      }

      void showEvent(Json event) {
        if (_authorityRevoked) return;
        if (event['type'] == 'runStarted' && images.isNotEmpty) {
          pendingImagePaths = const [];
        }
        if (event['type'] == 'modelAttemptFailed' ||
            event['type'] == 'modelAttemptAborted') {
          streamed = false;
        }
        view.event(event);
      }

      final primary = s;
      Json? chosen;
      AgentBinding? preparedScope;
      Json? expertPrices;
      ModelClient? expertClient;
      TurnOutcome? routed;
      try {
        routed = await _handoff(primary, _openExpertSources).dispatch(
          id,
          message,
          limits: (
            maxTurns: execution?.maxTurns,
            tokenBudget: profile['limits']?['turnTokens'] as int?,
            costLimit: cliBudget ?? micros(profile['limits']?['turnCost']),
            deadline: null,
          ),
          resume: resume,
          permissionMode: permissionMode,
          images: images,
          cancel: token,
          knownExpert: expertOwner != null,
          onOwnershipDetails: (owner) =>
              _setExpertOwner(owner, prepared: preparedScope, settings: chosen),
          prepare: (scope, limits, currency) {
            if (addTokens != null || addCost != null) {
              throw const FormatException(
                'Expert turns retain their original limits.',
              );
            }
            final settings = chosen = _memberProfile(
              scope.definition,
              expert: true,
            );
            expertPrices = executionPrices(settings, limits.costLimit);
            if (!resume)
              ExpertHandoff.validatePricing(
                limits.costLimit,
                currency,
                expertPrices,
              );
            expertClient = scope.buildClient();
            preparedScope = scope;
          },
          run: (expert, limits) async {
            s = _executingExpert = expert;
            final scope = expert.agent!;
            _retainExpertAuthority(scope);
            final settings = chosen!;
            rate = (model: usageModel(settings), prices: settings['prices']);
            turnConnection = settings['connection'] ?? settings['provider'];
            line('Owner: ${scope.definition.name} · /return');
            return expert.submit(
              id,
              message,
              null,
              (_) async => false,
              client: expertClient,
              redactInputEvidence: expertClient is ScriptedClient
                  ? (text, found) => redactScriptedMcpInput(
                      text,
                      found,
                      (value) => redactApprovalValue(value) != value,
                      knownScalar: isApprovalCredentialScalar,
                    )
                  : null,
              policy: _policyFor(
                scope: scope,
                sources: _openExpertSources(),
                model: _describeModel(settings, expertClient),
              ),
              images: images,
              resume: resume,
              expectedPauseSequence: expectedPauseSequence,
              cancel: token,
              maxTurns: limits.maxTurns,
              tokenBudget: limits.tokenBudget,
              costLimit: limits.costLimit,
              deadline: limits.deadline,
              prices: expertPrices == null
                  ? null
                  : {...expertPrices!, 'key': modelLabel(rate.model, l)},
              outputReserve: settings['maxOutputTokens'],
              contextWindow: settings['contextWindow'],
              compactionRatio: settings['contextCompactionRatio'] as num?,
              strictLimits: strictLimits || execution != null,
              nonInteractive: execution != null,
              pauseOnUnansweredQuestion: pauseOnUnansweredQuestion,
              promptQuestion: execution == null ? view.ask : null,
              validateAnswer: validateAnswer,
              logDeltas: config.secrets.isEmpty && validateAnswer == null,
              onDelta: showDelta,
              onEvent: showEvent,
            );
          },
        );
      } on AgentAuthorityChanged {
        if (expertOwner != null) _markExpertRevoked();
        await _releaseExpertSources();
        rethrow;
      } finally {
        _executingExpert = null;
        if (routed?.status == 'cancelled') {
          try {
            _expertAuthority?.checkAuthority();
          } on AgentAuthorityChanged {
            _markExpertRevoked();
          }
        }
        if (expertOwner == null) {
          await _releaseExpertSources();
        } else if (_expertAuthorizationChanged ||
            routed?.status == 'cancelled') {
          await _closeExpertConnections();
        }
      }

      if (routed != null) outcome = routed;
      final orchestrator = routed == null ? taskRuntime : null;
      var request = id;
      var resuming = resume;
      if (routed == null) {
        if (client == null) {
          final built = member?.buildClient() ?? catalog.build(profile);
          if (member == null && built is WireClient) {
            _modelInstructions = built.instructions;
            built.instructions = instructions(_modelInstructions);
          }
          client = built;
        }
        final prices = executionPrices(profile, cliBudget);
        member?.checkAuthority();
        final roles = member == null
            ? catalog.resolveSubagentRoles()
            : const <Never>[];
        final taskProfile = Map<String, dynamic>.of(profile);
        while (routed == null) {
          outcome = await s.submit(
            request,
            message,
            null,
            (_) async => false,
            client: client,
            images: resuming ? const [] : images,
            redactInputEvidence: client is ScriptedClient
                ? (text, found) => redactScriptedMcpInput(
                    text,
                    found,
                    (value) => redactApprovalValue(value) != value,
                    knownScalar: isApprovalCredentialScalar,
                  )
                : null,
            logDeltas: config.secrets.isEmpty && validateAnswer == null,
            cancel: token,
            policy: policy,
            resume: resuming,
            expectedPauseSequence: expectedPauseSequence,
            orchestrator: orchestrator,
            taskEnvironment: orchestrator == null
                ? null
                : (tools, gate, deadline) {
                    final environment = TaskEnvironment(
                      workspace: workspace.path,
                      model: () => catalog.build(taskProfile),
                      roles: roles,
                      permissionMode: permissionMode,
                      tools: {
                        ...tools,
                        ...taskToolNames,
                        if (roles.any(
                          (role) =>
                              role.tools?.contains(teamWorkToolName) == true,
                        ))
                          teamWorkToolName,
                      },
                      policy: gate,
                      event: (event) => view.event(event),
                      approve: execution == null ? view.approve : null,
                      externalApprovals:
                          engine?.externalApprovals == true &&
                          execution == null,
                      approvalTtl:
                          engine?.approvalTtl ?? const Duration(minutes: 15),
                      outputReserve: profile['maxOutputTokens'] as int? ?? 8192,
                      // Journal evidence includes prose such as denial feedback.
                      // Preserve context while removing each known value.
                      redact: (value) => s.redactInputCredentials(value, [
                        ...config.secrets,
                        ...capabilities.secrets,
                      ]),
                      redactScalar: isApprovalCredentialScalar,
                      deadline: deadline,
                      privatePaths: [config.file.absolute.path],
                      resumeContext: taskResumeContext,
                    );
                    final sessionId = p.basename(s.directory.path);
                    _retireTeamAuthority();
                    _releaseTeamAuthority = orchestrator.setTeamAuthority(
                      sessionId,
                      environment,
                      currentRoles: _teamRolesLoader(config),
                    );
                    // Authority may be temporarily unavailable. Leave active
                    // leases intact until a later scheduling pass can verify them.
                    try {
                      orchestrator.reconcileTeamAuthority(sessionId);
                    } on ToolFailure catch (error) {
                      if (error.reason != 'teamAuthorityUnavailable') rethrow;
                    }
                    return environment;
                  },
            outputReserve: profile['maxOutputTokens'],
            contextWindow: profile['contextWindow'],
            compactionRatio: profile['contextCompactionRatio'] as num?,
            tokenBudget: profile['limits']?['turnTokens'],
            costLimit: cliBudget ?? micros(profile['limits']?['turnCost']),
            prices: prices == null ? null : {...prices, 'key': modelName},
            hooks: _hooks,
            validateAnswer: validateAnswer,
            maxTurns: execution?.maxTurns,
            nonInteractive: execution != null,
            strictLimits: strictLimits || execution != null,
            pauseOnUnansweredQuestion: pauseOnUnansweredQuestion,
            addTokens: request == id ? addTokens : null,
            addCost: request == id ? addCost : null,
            promptQuestion: execution == null ? view.ask : null,
            onDelta: showDelta,
            onEvent: showEvent,
          );
          await requireMemberAuthority();
          final pause = s.transcript.pause;
          if (outcome.status != 'paused' ||
              outcome.duplicate ||
              orchestrator == null ||
              pause?['reason'] != 'awaitingTasks')
            break;
          await orchestrator.wait(
            p.basename(s.directory.path),
            pause!['taskWait'] as Json,
            token,
          );
          final spec = pause['taskWait'] as Json;
          if (spec['hostResume'] != null && detaching?.call() == true) {
            detachedExternal = true;
            break;
          }
          expectedPauseSequence = pause['sequence'] as int;
          request = spec['hostResume'] != null
              ? externalResumeRequest(pause)
              : newId();
          resuming = true;
        }
      }
      if (token.cancelled && !detachedExternal) {
        await orchestrator?.cancelRun(
          p.basename(s.directory.path),
          outcome.turnId,
        );
      }
      lastTurnStatus = outcome.status;
      view.finishStream();
      if (routed?.status == 'paused' && !_expertAuthorizationChanged) {
        line('Expert turn paused. Use /resume-expert or /return.');
      }
      final transcript = identical(s, primary) || outcome.status != 'cancelled'
          ? s.transcript
          : null;
      lastTurnTranscript = transcript;
      if (execution != null ||
          outcome.duplicate ||
          outcome.status == 'paused') {
        return outcome;
      }
      if (outcome.status == 'cancelled') {
        view.cancelled(
          completedSteps(transcript?.events ?? const [], outcome.turnId),
        );
      } else if (outcome.status != 'completed') {
        final reason =
            transcript?.finishes[outcome.turnId]?['reason'] ??
            outcome.answer ??
            'unknown reason';
        line('error: turn ${outcome.status}: $reason');
        if (turnConnection != null &&
            (transcript?.events ?? const []).any(
              (e) =>
                  e['runId'] == outcome.turnId &&
                  e['type'] == 'modelAttemptFailed' &&
                  (e['error']?['httpStatus'] == 401 ||
                      e['error']?['kind'] == 'authentication'),
            )) {
          line(
            l(
              'Use /connect $turnConnection to replace the API key, then send your message again.',
              '用 /connect $turnConnection 更换 API 密钥，然后重新发送消息。',
            ),
          );
        }
      } else if (!streamed && outcome.answer != null) {
        view.nonStreamedAnswer(outcome.answer!);
      }
      if (outcome.code == 0 && identical(s, primary)) queued = s.queuedInput;
      showUsageFooter(
        (transcript?.events ?? const []).where(
          (row) => row['runId'] == outcome.turnId,
        ),
        rate: rate,
      );
    } finally {
      active = null;
      try {
        if (!_memberAuthorized()) await _revokedRelease;
      } finally {
        view.turnEnded();
      }
    }
    if (queued != null) {
      line("you (queued)> ${queued.evidence}");
      await turn(
        queued.text,
        requestId: queued.requestId,
        onTurnStarted: onTurnStarted,
      );
    }
    return outcome;
  }

  void _attachRemote(DurableSession bound) {
    if (connectSession == null) return;
    late final RemoteSession remote;
    remote = connectSession!(
      p.basename(bound.directory.path),
      (event) {
        if (identical(_remote, remote)) _remoteEvent(remote, event);
      },
      (error) {
        if (!identical(_remote, remote)) return;
        _detachRemote();
        line('Harness daemon disconnected. Send a message to reconnect.');
      },
    );
    _remote = remote;
    // Attaching is also initiated when a session is selected, with no turn.
    unawaited(remote.ready.then<void>((_) {}, onError: (Object _) {}));
  }

  void _detachRemote() {
    final remote = _remote;
    if (remote == null) return;
    _remote = null;
    _remoteEnded();
    remote.close();
  }

  void _remoteEnded() {
    _removeRemoteCancel?.call();
    _removeRemoteCancel = null;
    _remoteRequestId = null;
    active = null;
    _dismissRemotePrompt();
    view.turnEnded();
  }

  void _dismissRemotePrompt() {
    if (_remotePrompt == null) return;
    _remotePrompt = null;
    if (view case final RemotePromptView promptView)
      promptView.dismissRemotePrompt();
  }

  void _remoteActive(RemoteSession remote, String requestId) {
    if (_remoteRequestId == requestId) return;
    _removeRemoteCancel?.call();
    _remoteRequestId = requestId;
    final token = active =
        (requestId == _submittingRequestId ? _submittingCancellation : null) ??
        Cancellation();
    _removeRemoteCancel = token.onCancel(() {
      unawaited(
        remote
            .call('session.cancel', {'requestId': requestId})
            .then<void>((_) {}, onError: (Object _) {}),
      );
    });
  }

  Future<TurnOutcome> _remoteTurn(
    String text,
    String requestId,
    Cancellation? cancellation, {
    required bool resume,
    int? addTokens,
    int? addCost,
  }) async {
    final remote = _remote!;
    if (active != null || _submittingRequestId != null) {
      throw StateError('A turn is already running in this session.');
    }
    final token = cancellation ?? Cancellation();
    _submittingRequestId = requestId;
    _submittingCancellation = token;
    try {
      // This feed can be shared by later submissions in the same terminal.
      // Cancel the pending prompt without tearing down the attachment.
      await Future.any([remote.ready, token.signal]);
      if (token.cancelled) {
        lastTurnStatus = 'cancelled';
        view.cancelled(0);
        return TurnOutcome(requestId, 'cancelled', 130);
      }
      if (active != null) {
        throw StateError('A turn is already running in this session.');
      }
      final result =
          await remote.call('session.turn', {
                'text': text,
                'requestId': requestId,
                'resume': resume,
                'cwd': config.host.cwd.absolute.path,
                'config': config.file.absolute.path,
                'model': profile['provider'] == 'scripted'
                    ? (demo ? 'scripted' : 'scripted:test')
                    : profile['profile'] ?? modelName,
                'permissionMode': permissionMode,
                'sandboxEnabled': sandboxEnabled,
                'images': pendingImagePaths,
                'addTokens': addTokens,
                'addCost': addCost,
              })
              as Json;
      await remote.through(result['cursor'] as int);
      lastTurnStatus = result['status'] as String;
      return TurnOutcome(
        result['turnId'] as String,
        lastTurnStatus!,
        result['code'] as int,
        answer: result['answer'] as String?,
        duplicate: result['duplicate'] as bool,
      );
    } finally {
      _submittingRequestId = null;
      _submittingCancellation = null;
    }
  }

  String? _reportedExternalIntervention;

  void _reportExternalIntervention(Json event) {
    final id = event['requestId'] as String;
    if (_reportedExternalIntervention == id) return;
    _reportedExternalIntervention = id;
    view.notice(
      'External continuation $id was interrupted. Review the session before continuing.',
    );
  }

  void _remoteEvent(RemoteSession remote, Json event) {
    switch (event['kind']) {
      case 'ready':
        _updateRemoteSandbox(event['sandbox']);
        if (event['externalIntervention'] case final Json recovery) {
          _reportExternalIntervention(recovery);
        }
        if (event['requestId'] case final String id) _remoteActive(remote, id);
        if (event['prompt'] case final Json prompt)
          _remoteEvent(remote, prompt);
      case 'sandbox':
        _updateRemoteSandbox(event['sandbox']);
      case 'externalIntervention':
        _reportExternalIntervention(event['value'] as Json);
      case 'started':
        _remoteActive(remote, event['requestId'] as String);
      case 'ended':
        if (_remoteRequestId == event['requestId']) _remoteEnded();
      case 'dismiss':
        _dismissRemotePrompt();
      case 'approval' || 'question':
        final value = event['value'] as Json;
        final question = event['kind'] == 'question';
        final id = value[question ? 'questionId' : 'approvalId'];
        if (_remotePrompt == id) return;
        _dismissRemotePrompt();
        _remotePrompt = id;
        unawaited(_respondToRemotePrompt(remote, id, value, question));
      case 'event':
        final value = event['value'] as Json;
        if (value['type'] == 'runStarted' &&
            value['requestId'] == _submittingRequestId) {
          pendingImagePaths = const [];
        }
        view.event(value);
      case 'delta':
        view.delta(event['text'] as String);
      case 'finishStream':
        view.finishStream();
      case 'notice':
        view.notice(event['text'] as String);
      case 'info':
        view.info(event['title'] as String, event['value'] as Json);
      case 'usageFooter':
        view.usageFooter(event['text'] as String);
      case 'usageReport':
        view.usageReport(event['text'] as String);
      case 'answer':
        view.nonStreamedAnswer(event['text'] as String);
      case 'cancelled':
        view.cancelled(event['steps'] as int);
    }
  }

  Future<void> _respondToRemotePrompt(
    RemoteSession remote,
    Object? id,
    Json value,
    bool question,
  ) async {
    bool pending() =>
        identical(_remote, remote) &&
        _remotePrompt == id &&
        (view is! RemotePromptView ||
            (view as RemotePromptView).acceptsRemoteResponse);
    try {
      if (question) {
        final answer = await view.ask(value);
        if (pending() && answer != null) {
          await remote.call('question.submit', {
            'questionId': id,
            if (value['taskId'] is String) 'taskId': value['taskId'],
            'answer': answer,
          });
        }
      } else {
        final decision = await view.approve(value);
        if (pending()) {
          final receipt =
              await remote.call('approval.submit', {
                    'approvalId': id,
                    'payloadDigest': value['payloadDigest'],
                    'origin': value['origin'],
                    'grant': decision.grant,
                    'reason': decision.reason,
                  })
                  as Json;
          if (receipt['receipt'] == 'conflict') {
            line('Another client already decided this approval.');
          }
        }
      }
    } catch (e) {
      if (pending()) line('Could not submit response: $e');
    }
  }

  int? micros(num? n) => n == null ? null : (n * 1000000).round();
}

/// Tool calls in [turnId] that finished successfully, including commands
/// left running in the background. Results carry no status when they
/// succeed, so only explicit failures and nonzero exit codes count against
/// them.
int completedSteps(Iterable<Map<String, Object?>> events, String turnId) =>
    events.where((e) {
      if (e['runId'] != turnId || e['type'] != 'toolFinished') return false;
      final result = e['result'];
      if (result is! Map) return true;
      final status = result['status'] ?? 'ok';
      return (status == 'ok' || status == 'running') &&
          (result['exitCode'] ?? 0) == 0;
    }).length;
