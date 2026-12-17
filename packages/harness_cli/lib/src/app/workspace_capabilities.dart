import 'dart:convert';
import 'package:flutter_agent_harness/configuration.dart';
import 'dart:io';
import 'package:flutter_agent_harness/local_capabilities.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:path/path.dart' as p;
import 'package:flutter_agent_harness/policy_host.dart' show digest;
import 'config.dart';
import 'workspace_info.dart';

LocalCapabilities workspaceLocalCapabilities(
  Settings config,
  String workspace, {
  bool discoverSkills = false,
}) {
  Json readCapabilitySettings() {
    if (!config.file.existsSync()) return const {};
    try {
      // A settings link can change after startup. Resolve it again before
      // admitting any source or reopening an approval.
      return workspaceCapabilities(
        JsonFileSource(privateMcpFile(config, workspace)).read(),
        workspace,
      );
    } on FormatException {
      throw ToolFailure('capabilityConfigurationUnavailable');
    } on FileSystemException {
      throw ToolFailure('capabilityConfigurationUnavailable');
    }
  }

  final workspaces = config.data['capabilities'];
  final initial = workspaces is Json ? workspaces[workspace] : null;
  if (initial != null && initial is! Json) {
    throw const FormatException(
      'Expected an object for workspace capabilities.',
    );
  }
  var trusted = true;
  if (config.file.existsSync()) {
    try {
      privateMcpFile(config, workspace);
    } on FormatException {
      if (initial != null || config.data.containsKey('mcpServers')) rethrow;
      // A project settings file can configure a regular CLI session.
      // Only an operator-owned settings file can register capabilities.
      trusted = false;
    }
  }
  return LocalCapabilities(
    trusted ? workspaceCapabilities(config.data, workspace) : const {},
    currentConfiguration: trusted ? readCapabilitySettings : null,
    environment: config.host.environment,
    redact: config.redact,
    skillDirectories: discoverSkills
        ? _skillDirectories(config, workspace)
        : const [],
  );
}

Json workspaceCapabilities(
  Object? settings,
  String workspace, {
  Json Function()? readProject,
}) {
  if (settings is! Json) throw const FormatException();
  final workspaces = settings['capabilities'];
  if (workspaces != null &&
      (settings['schemaVersion'] != 2 || workspaces is! Json))
    throw const FormatException();
  final source = workspaces?[workspace] ?? <String, dynamic>{};
  if (source is! Json) throw const FormatException();
  final global = settings['mcpServers'] ?? <String, dynamic>{};
  final overrides = source['mcpServers'] ?? <String, dynamic>{};
  final legacy = source['mcp'] ?? <String, dynamic>{};
  if (global is! Json || overrides is! Json || legacy is! Json)
    throw const FormatException();
  final trust = source['mcpTrust'];
  final project = trust is Json && trust.isNotEmpty
      ? (readProject ?? () => projectMcpServers(workspace))()
      : const <String, dynamic>{};
  return {
    ...source,
    'mcp': {
      ...global,
      for (final e in project.entries)
        if (trust is Json && trust[e.key] == mcpFingerprint(e.key, e.value))
          e.key: e.value,
      ...legacy,
      ...overrides,
    },
  };
}

String mcpFingerprint(String name, Object? config) =>
    digest({'name': name, 'config': config});

Json projectMcpServers(String workspace) {
  return decodeProjectMcp(readProjectMcp(workspace).text);
}

({String path, String? text}) readProjectMcp(String workspace) {
  final root = projectRoot(Directory(workspace));
  final file = File(p.join(root.path, '.mcp.json'));
  if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
      FileSystemEntityType.file)
    return (path: file.path, text: null);
  if (file.lengthSync() > 128 * 1024)
    throw const FormatException('MCP configuration exceeds 128 KiB.');
  return (path: file.path, text: file.readAsStringSync());
}

Json decodeProjectMcp(String? text) {
  if (text == null) return {};
  final document = jsonDecode(text);
  if (document is! Json ||
      document['mcpServers'] is! Json ||
      (document['mcpServers'] as Json).length > 32)
    throw const FormatException('Invalid project MCP configuration.');
  return document['mcpServers'];
}

File privateMcpFile(Settings config, String workspace) {
  final file = config.file;
  final configured = p.normalize(p.absolute(file.path));
  final resolved = file.existsSync()
      ? file.resolveSymbolicLinksSync()
      : p.join(canonicalStorePath(file.parent), p.basename(file.path));
  final project = projectRoot(Directory(workspace)).path;
  if ([
    configured,
    resolved,
  ].any((path) => p.equals(project, path) || p.isWithin(project, path))) {
    throw const FormatException(
      'Capability configuration must be outside the workspace.',
    );
  }
  return File(resolved);
}

List<SkillDirectory> _skillDirectories(Settings config, String workspace) {
  final root = projectRoot(Directory(workspace)).path;
  final result = <SkillDirectory>[];
  for (var at = workspace; ; at = p.dirname(at)) {
    final path = p.join(at, '.agents', 'skills');
    final relative = p.split(p.relative(path, from: root)).join('/');
    result.add((root: root, directory: relative, source: 'project $relative'));
    if (p.equals(at, root)) break;
  }
  final home = config.paths.home;
  if (home != null && home.isNotEmpty) {
    try {
      result.add((
        root: Directory(home).resolveSymbolicLinksSync(),
        directory: '.agents/skills',
        source: 'user ~/.agents/skills',
      ));
    } on FileSystemException {
      // The host may not have a local home directory.
    }
  }
  return result;
}
