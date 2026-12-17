import 'dart:convert';
import 'dart:io';

import 'capability.dart';
import 'model.dart';
import 'orchestrator.dart' show TaskRole;
import 'policy.dart';
import 'runtime.dart';
import 'src/digest.dart';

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
    String? authorityRevision,
    void Function()? checkAuthority,
  }) => bind(
    workspace: workspace.resolveSymbolicLinksSync(),
    parent: parent,
    authorityRevision: authorityRevision,
    checkAuthority: checkAuthority,
  );

  /// Changing the authority revision prevents replay of the old transcript.
  AgentBinding bind({
    required String workspace,
    String? parent,
    String? authorityRevision,
    void Function()? checkAuthority,
  }) => AgentBinding._(
    this,
    Map.unmodifiable({
      'name': name,
      'workspace': workspace,
      if (parent != null) 'parent': parent,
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
      }),
    }),
    checkAuthority,
  );
}

/// Durable scope for an agent instance. The host supplies the logical
/// workspace, parent session identity and any trusted authority check.
final class AgentBinding {
  AgentBinding._(this.definition, this.identity, this._checkAuthority);
  final AgentDefinition definition;
  final Json identity;
  final void Function()? _checkAuthority;

  void checkAuthority() => _checkAuthority?.call();

  String capMode(String requested) =>
      permissionModeRank(requested) <=
          permissionModeRank(definition.permissionMode)
      ? requested
      : definition.permissionMode;

  bool allowsTool(String name, Tool tool) =>
      tool.metaFor(name).resourceKind != 'path' &&
      !const {
        'command',
        'shell',
        'job',
      }.contains(tool.metaFor(name).resourceKind) &&
      (definition.tools.contains(name) ||
          (name.startsWith('mcp__') &&
              definition.tools.contains('mcp_invoke') &&
              tool.resolveCapability != null));

  bool allowsCapability(CapabilityResource resource) {
    final parts = resource.id.split(':');
    if (parts.length < 2) return true;
    return switch (parts.first) {
      'host' => resource.id == 'host:catalog',
      'skills' => definition.skills.contains(parts[1]),
      'mcp' => definition.mcp.contains(parts[1]),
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
