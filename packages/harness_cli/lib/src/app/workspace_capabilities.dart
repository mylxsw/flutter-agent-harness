import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/local_capabilities.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:path/path.dart' as p;
import 'config.dart';

LocalCapabilities workspaceLocalCapabilities(
  Settings config,
  String workspace,
) {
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
