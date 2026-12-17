import 'dart:io';
import 'dart:convert';

import 'package:path/path.dart' as p;
import 'package:flutter_agent_harness/rules.dart';

import 'package:flutter_agent_harness/agent.dart';
import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/policy_host.dart';
import 'package:flutter_agent_harness/runtime.dart';

import 'config.dart';
import 'workspace_capabilities.dart';

Map<String, AgentDefinition> agentDefinitions(Json data) {
  final definitions = data['agents'] ?? <String, dynamic>{};
  if (definitions is! Json) {
    throw const FormatException('agents must be an object.');
  }
  return {
    for (final entry in definitions.entries)
      entry.key: _definition(entry.key, entry.value),
  };
}

AgentDefinition _definition(String name, Object? input) {
  if (input is! Json ||
      input.keys.any(
        (name) => !const {
          'model',
          'instructions',
          'thinkingLevel',
          'permissionMode',
          'tools',
          'skills',
          'mcp',
        }.contains(name),
      ) ||
      input['model'] is! String ||
      input['instructions'] is! String ||
      (input.containsKey('permissionMode') &&
          input['permissionMode'] is! String) ||
      (input.containsKey('thinkingLevel') &&
          !ThinkingLevel.values.any(
            (level) => level.name == input['thinkingLevel'],
          ))) {
    throw const FormatException('Invalid agents entry.');
  }
  List<String> names(String field) {
    if (!input.containsKey(field)) return const [];
    final list = input[field];
    if (list is! List || list.any((value) => value is! String)) {
      throw FormatException('agents.$field must be a list of names.');
    }
    return list.cast<String>();
  }

  final level = input['thinkingLevel'];
  return AgentDefinition(
    name: name,
    model: input['model'],
    instructions: input['instructions'],
    thinkingLevel: level == null ? null : ThinkingLevel.values.byName(level),
    permissionMode: input['permissionMode'] ?? 'default',
    tools: names('tools'),
    skills: names('skills'),
    mcp: names('mcp'),
  );
}

/// A configured binding can no longer authorize new work.
final class AgentAuthorityChanged extends FormatException {
  const AgentAuthorityChanged({this.diagnostic})
    : super('Agent authority changed. Select an authorized agent.');
  final String? diagnostic;
}

AgentBinding? configuredAgent(
  Settings config,
  String workspace, {
  String? selection,
  bool expert = false,
  ModelClient Function(AgentDefinition, String?)? modelFactory,
  String? Function(Json)? memorySource,
}) {
  final name = selection ?? config.flags['--agent'];
  if (name == null) return null;
  final definition = config.agents[name];
  if (definition == null)
    throw const FormatException(
      'Unknown agent. Use harness agents to list names.',
    );
  if (!expert &&
      (config.flags.containsKey('--model') ||
          config.flags.containsKey('--profile'))) {
    throw const FormatException('The selected agent supplies the model.');
  }

  final ruleStore = RuleStore(
    Directory(p.join(config.store.path, 'policy')),
    workspace,
  );
  String revision(Json data, List<Json> rules, String? projectText) {
    if (data['schemaVersion'] != 2) throw const FormatException();
    final capabilities = workspaceCapabilities(
      data,
      workspace,
      readProject: () => decodeProjectMcp(projectText),
    );
    return digest({
      'definition': data['agents']?[name],
      'connections': data['connections'] ?? const {},
      'defaultModel': data['defaultModel'],
      'aliases': data['aliases'] ?? const {},
      'models': data['models'] ?? const {},
      'policy': data['policy'],
      'denyRules': RuleStore.fold(
        rules,
      ).where((rule) => rule['effect'] == 'deny').toList(),
      'sandbox': data['sandbox'],
      for (final (key, allowed) in [
        ('skills', definition.skills),
        ('trustedSkills', definition.skills),
        ('mcp', definition.mcp),
      ])
        key: {
          for (final entry in (capabilities[key] as Json? ?? const {}).entries)
            if (allowed.contains(entry.key)) entry.key: entry.value,
        },
    });
  }

  final path = privateMcpFile(config, workspace);
  ({String path, String? text})? project(Json data) {
    final trust = data['capabilities']?[workspace]?['mcpTrust'];
    return trust is Json && trust.isNotEmpty ? readProjectMcp(workspace) : null;
  }

  final initial = revision(
    config.data,
    ruleStore.revisionSnapshot(),
    project(config.data)?.text,
  );
  Json? verifiedData;
  ({String path, String? text})? verifiedProject;
  String? verifiedConfig;
  List<Json>? verifiedRules;
  void check() {
    try {
      final current = privateMcpFile(config, workspace);
      if (current.path == path.path) {
        final text = current.readAsStringSync();
        final rules = ruleStore.revisionSnapshot();
        final data = text == verifiedConfig ? verifiedData : jsonDecode(text);
        if (data is! Json) throw const FormatException();
        final currentProject = project(data);
        if (text == verifiedConfig &&
            identical(rules, verifiedRules) &&
            currentProject == verifiedProject)
          return;
        if (revision(data, rules, currentProject?.text) == initial) {
          verifiedConfig = text;
          verifiedData = data;
          verifiedProject = currentProject;
          verifiedRules = rules;
          return;
        }
      }
    } on FormatException {
      throw const AgentAuthorityChanged(
        diagnostic: 'Agent configuration is invalid.',
      );
    } on FileSystemException catch (error) {
      if (error.osError?.errorCode != 2) {
        throw const AgentAuthorityChanged(
          diagnostic: 'Agent configuration could not be read.',
        );
      }
    } on TypeError {
      throw const AgentAuthorityChanged(
        diagnostic: 'Agent configuration is invalid.',
      );
    }
    throw const AgentAuthorityChanged();
  }

  final binding = definition.bindDirectory(
    Directory(workspace),
    authorityRevision: initial,
    checkAuthority: check,
    modelFactory: modelFactory == null
        ? null
        : (memory) => modelFactory(definition, memory),
    memorySource: memorySource,
  );
  binding.checkAuthority();
  return binding;
}
