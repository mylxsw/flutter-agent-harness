import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/local_capabilities.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:path/path.dart' as p;
import 'config.dart';
import 'workspace_info.dart';

LocalCapabilities workspaceLocalCapabilities(
  Settings config,
  String workspace, {
  bool discoverSkills = false,
}) {
  File trustedCapabilityFile() {
    final configured = p.normalize(p.absolute(config.file.path));
    final resolved = config.file.resolveSymbolicLinksSync();
    if ([
      configured,
      resolved,
    ].any((path) => p.equals(workspace, path) || p.isWithin(workspace, path))) {
      throw const FormatException(
        'Capability configuration must be outside the workspace.',
      );
    }
    return File(resolved);
  }

  Json readCapabilitySettings() {
    if (!config.file.existsSync()) return const {};
    try {
      // A settings link can change after startup. Resolve it again before
      // admitting any source or reopening an approval.
      return workspaceCapabilities(
        jsonDecode(trustedCapabilityFile().readAsStringSync()),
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
      trustedCapabilityFile();
    } on FormatException {
      if (initial != null) rethrow;
      // A project settings file can configure a regular CLI session.
      // Only an operator-owned settings file can register capabilities.
      trusted = false;
    }
  }
  return LocalCapabilities(
    initial as Json? ?? const {},
    currentConfiguration: trusted ? readCapabilitySettings : null,
    environment: config.host.environment,
    redact: config.redact,
    skillDirectories: discoverSkills
        ? _skillDirectories(config, workspace)
        : const [],
  );
}

Json workspaceCapabilities(Object? settings, String workspace) {
  if (settings is! Json) throw const FormatException();
  final workspaces = settings['capabilities'];
  if (workspaces == null) return const {};
  if (settings['schemaVersion'] != 2 || workspaces is! Json) {
    throw const FormatException();
  }
  final source = workspaces[workspace];
  if (source == null) return const {};
  if (source is! Json) throw const FormatException();
  return source;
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
