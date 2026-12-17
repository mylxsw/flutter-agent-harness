part of '../durable.dart';

/// Operator-owned settings for an independent member. Omitted allowlists
/// admit nothing. Sources use their unqualified names.
final class AgentDefinition {
  AgentDefinition({
    required this.name,
    required this.model,
    required this.instructions,
    this.thinkingLevel,
    this.createClient,
    this.modelRevision,
    this.permissionMode = 'default',
    Iterable<String> tools = const [],
    Iterable<String> skills = const [],
    Iterable<String> mcp = const [],
  }) : tools = Set.unmodifiable(tools),
       skills = Set.unmodifiable(skills),
       mcp = Set.unmodifiable(mcp) {
    if (!TaskRole.isValidName(name) ||
        model.isEmpty ||
        model.contains(RegExp(r'\s')) ||
        instructions.trim().isEmpty ||
        utf8.encode(instructions).length > 64 * 1024 ||
        this.tools.any((tool) => !TaskRole.isValidToolName(tool)) ||
        [...this.skills, ...this.mcp].any(
          (source) => !RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$').hasMatch(source),
        )) {
      throw const FormatException('Invalid agent definition.');
    }
    parsePermissionMode(permissionMode);
  }

  final String name, model, instructions, permissionMode;
  final ThinkingLevel? thinkingLevel;
  final String? modelRevision;
  final ModelClient Function(
    String model,
    String instructions,
    ThinkingLevel? thinkingLevel,
  )?
  createClient;

  /// Reuses the host's existing role client factory and model settings.
  factory AgentDefinition.fromRole(
    TaskRole role, {
    Iterable<String> skills = const [],
    Iterable<String> mcp = const [],
    String permissionMode = 'default',
  }) => AgentDefinition(
    name: role.name,
    model: role.model,
    instructions: role.instructions,
    thinkingLevel: role.thinkingLevel,
    createClient: role.createClient,
    modelRevision: role.modelRevision,
    tools: role.tools ?? const [],
    skills: skills,
    mcp: mcp,
    permissionMode: permissionMode,
  );

  ModelClient buildClient({String? memory}) {
    final factory = createClient;
    if (factory == null) throw StateError('Supply an agent model factory.');
    final brief = memory == null || memory.isEmpty
        ? instructions
        : '$instructions\n\nAgent memory:\n\n$memory';
    return factory(model, brief, thinkingLevel);
  }

  final Set<String> tools, skills, mcp;

  /// Bind a native workspace using the same canonical path as file sessions.
  AgentBinding bindDirectory(
    Directory workspace, {
    String? parent,
    AgentParentAuthority? parentAuthority,
    String? authorityRevision,
    void Function()? checkAuthority,
    ModelClient Function(String? memory)? modelFactory,
    String? Function(Json scope)? memorySource,
  }) => bind(
    workspace: workspace.resolveSymbolicLinksSync(),
    parent: parent,
    parentAuthority: parentAuthority,
    authorityRevision: authorityRevision,
    checkAuthority: checkAuthority,
    modelFactory: modelFactory,
    memorySource: memorySource,
  );

  /// Changing the authority revision prevents replay of the old transcript.
  AgentBinding bind({
    required String workspace,
    String? parent,
    AgentParentAuthority? parentAuthority,
    String? authorityRevision,
    void Function()? checkAuthority,
    ModelClient Function(String? memory)? modelFactory,
    String? Function(Json scope)? memorySource,
  }) {
    if (parent != null && parent != parentAuthority?.sessionId ||
        parentAuthority != null &&
            parentAuthority._binding.identity['workspace'] != workspace) {
      throw ArgumentError(
        'A verified parent in the same workspace is required.',
      );
    }
    parentAuthority?.check();
    return AgentBinding._(
      this,
      Map.unmodifiable({
        'name': name,
        'workspace': workspace,
        if (parentAuthority != null) 'parent': parentAuthority.sessionId,
        'revision': digest({
          'model': model,
          'modelRevision': modelRevision,
          'instructions': instructions,
          'thinkingLevel': thinkingLevel?.name,
          'permissionMode': permissionMode,
          'tools': tools.toList()..sort(),
          'skills': skills.toList()..sort(),
          'mcp': mcp.toList()..sort(),
          'authority': authorityRevision,
          if (parentAuthority != null)
            'parentAuthority': parentAuthority._binding.identity,
        }),
      }),
      checkAuthority,
      modelFactory,
      memorySource,
      parentAuthority,
    );
  }
}

/// A live delegation issued by a budgeted parent session. Host adapters
/// supply the parent's verified journal identity, policy and actual ledger.
final class AgentParentAuthority {
  AgentParentAuthority._live({
    required this.sessionId,
    required AgentBinding binding,
    required PolicyGate policy,
    required Set<String> turnTools,
    required Cancellation turnCancellation,
    required String Function() permissionMode,
    required BudgetLedger ledger,
    required Future<void> Function() flush,
    required void Function() verifyLive,
    DateTime? deadline,
  }) : _binding = binding,
       _policy = policy,
       _turnTools = turnTools,
       _turnCancellation = turnCancellation,
       _permissionMode = permissionMode,
       _ledger = ledger,
       _flush = flush,
       _deadline = deadline,
       _verifyLive = verifyLive;

  final String sessionId;
  final AgentBinding _binding;
  final PolicyGate _policy;
  final Set<String> _turnTools;
  final Cancellation _turnCancellation;
  final String Function() _permissionMode;
  final BudgetLedger _ledger;
  final DateTime? _deadline;
  final Future<void> Function() _flush;
  final void Function() _verifyLive;
  final _children = <(Cancellation, Completer<void>)>{};
  bool _closed = false;

  void check() {
    if (_closed) throw StateError('Parent agent authority was released.');
    _verifyLive();
    _binding.checkAuthority();
  }

  bool admits(String name) =>
      _turnTools.contains(name) ||
      name.startsWith('mcp__') && _turnTools.contains('mcp_invoke');

  Future<void> refreshRules() async {
    check();
    if (_policy case final WorkspaceGrantPolicy policy) {
      await policy.refreshRules();
    }
    check();
  }

  Json decision(String name, Tool tool, Json arguments) {
    check();
    final decision = _policy.decision(name, tool, arguments);
    return {
      'verdict': decision['verdict'],
      'fingerprint': decision['fingerprint'],
    };
  }

  bool mayAdvertise(String name, Tool tool) {
    check();
    final policy = _policy;
    return admits(name) &&
        (policy is! HarnessPolicy || policy.mayAdvertise(name, tool));
  }

  bool canDiscover(String name, CapabilityResource resource) {
    check();
    if (!admits(name)) return false;
    final policy = _policy;
    return policy is! HarnessPolicy || policy.canDiscover(name, resource);
  }

  void Function() _retain(Cancellation token) {
    check();
    final lease = Completer<void>();
    _children.add((token, lease));
    final stop = _turnCancellation.onCancel(token.cancel);
    return () {
      stop();
      _children.remove((token, lease));
      lease.complete();
    };
  }

  Future<void> _close() async {
    _closed = true;
    final children = _children.toList();
    for (final (token, _) in children) {
      token.cancel();
    }
    await Future.wait(children.map((child) => child.$2.future));
  }
}

/// Durable scope for an agent instance. The host supplies the logical
/// workspace, parent session identity and any trusted authority check.
final class AgentBinding {
  AgentBinding._(
    this.definition,
    this.identity,
    this._checkAuthority,
    this._modelFactory,
    this._memorySource,
    this.parentAuthority, {
    String? permissionCeiling,
  }) : _permissionCeiling = permissionCeiling;
  final AgentParentAuthority? parentAuthority;
  final String? _permissionCeiling;
  static final _issuedClients = Expando<AgentBinding>();
  final ModelClient Function(String? memory)? _modelFactory;
  final String? Function(Json scope)? _memorySource;

  /// The host reads its own isolated memory store using this immutable scope.
  String? readMemory() {
    checkAuthority();
    final memory = _memorySource?.call(identity);
    checkAuthority();
    if (memory != null && utf8.encode(memory).length > 64 * 1024) {
      throw const FormatException('Agent memory exceeds 64 KiB.');
    }
    return memory;
  }

  ModelClient buildClient() => prepareModel().client;

  ({ModelClient client, String? memory}) prepareModel() {
    final memory = readMemory();
    final client =
        _modelFactory?.call(memory) ?? definition.buildClient(memory: memory);
    if (_issuedClients[client] case final owner? when !identical(owner, this)) {
      throw StateError('Model client belongs to another agent scope.');
    }
    _issuedClients[client] = this;
    checkAuthority();
    return (client: client, memory: memory);
  }

  void verifyClient(ModelClient? client) {
    checkAuthority();
    if (client != null && !identical(_issuedClients[client], this)) {
      throw ArgumentError('Model client was not issued by this agent binding.');
    }
  }

  final AgentDefinition definition;
  final Json identity;
  final void Function()? _checkAuthority;

  void checkAuthority() {
    parentAuthority?.check();
    _checkAuthority?.call();
  }

  String capMode(String requested) {
    if (_permissionCeiling case final ceiling?
        when permissionModeRank(ceiling) < permissionModeRank(requested)) {
      requested = ceiling;
    }
    final parentMode = parentAuthority?._permissionMode();
    if (parentMode != null &&
        permissionModeRank(parentMode) < permissionModeRank(requested)) {
      requested = parentMode;
    }
    return permissionModeRank(requested) <=
            permissionModeRank(definition.permissionMode)
        ? requested
        : definition.permissionMode;
  }

  bool allowsTool(String name, Tool tool) {
    if (parentAuthority case final parent?) {
      if (!parent.admits(name) || !parent._binding.allowsTool(name, tool))
        return false;
      if (capMode('bypassPermissions') == 'plan' &&
          tool.metaFor(name).sideEffect != SideEffect.read)
        return false;
    }
    return tool.metaFor(name).resourceKind != 'path' &&
        !const {
          'command',
          'shell',
          'job',
        }.contains(tool.metaFor(name).resourceKind) &&
        (definition.tools.contains(name) ||
            (name.startsWith('mcp__') &&
                definition.tools.contains('mcp_invoke') &&
                tool.resolveCapability != null));
  }

  bool allowsCapability(CapabilityResource resource) {
    if (parentAuthority?._binding.allowsCapability(resource) == false)
      return false;
    final parts = resource.id.split(':');
    if (parts.length < 2) return true;
    return switch (parts.first) {
      'host' => resource.id == 'host:catalog',
      'skills' => definition.skills.contains(parts[1]),
      'mcp' =>
        definition.mcp.contains(parts[1]) &&
            (parentAuthority == null || capMode('bypassPermissions') != 'plan'),
      _ => false,
    };
  }

  static void verify(List<Json> rows, AgentBinding? agent) {
    final first = rows.firstOrNull;
    final saved = first?['agent'];
    if (saved == null && agent == null) return;
    if (agent == null ||
        saved is! Json ||
        digest(saved) != digest(agent.identity) ||
        first?['workspace'] != agent.identity['workspace']) {
      throw StateError('Session belongs to another agent scope or revision.');
    }
    if (rows.any((row) => row['type'] == 'agentArchived')) {
      throw StateError('Agent session is archived.');
    }
    agent.checkAuthority();
  }
}
