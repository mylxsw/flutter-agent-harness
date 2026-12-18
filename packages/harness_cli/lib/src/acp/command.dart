import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/policy.dart';

import '../app/config.dart';
import '../app/host.dart';
import 'rpc.dart';
import 'server.dart';

Future<int> runAcp(Settings config) async {
  final terminal = config.host.terminal;
  final cwd = config.flags['--workspace'];
  final workspace = cwd == null ? null : Directory(config.paths.absolute(cwd));
  if (workspace != null && !workspace.existsSync()) {
    throw const FormatException('--workspace must name an existing directory.');
  }
  final server = AcpServer(
    config,
    AcpRpc(
      terminal is IoTerminal
          ? (line) => stdout.add(utf8.encode(line))
          : terminal.write,
    ),
    terminal.writeError,
    defaultWorkspace: workspace == null
        ? null
        : Directory(workspace.resolveSymbolicLinksSync()),
  );
  await server.serve(
    terminal is IoTerminal
        ? stdin
              .transform(latin1.decoder)
              .transform(const LineSplitter())
              .map(_decodeLine)
        : terminal.lines,
    terminal.interruptEvents,
  );
  return 0;
}

String _decodeLine(String line) {
  // Decode each complete frame so bad UTF-8 produces one parse error and
  // does not interrupt the rest of the input stream.
  try {
    return utf8.decode(line.codeUnits);
  } on FormatException {
    return '';
  }
}

const acpUsage =
    'harness acp [--config FILE] [--store DIR] [--workspace DIR] '
    '[--model CONNECTION/MODEL|ALIAS | --profile ALIAS] '
    '[--permission-mode MODE] [--sandbox | --no-sandbox]';

void validateAcpArgs(
  Map<String, String> flags,
  List<String> positional,
  List<String> images,
) {
  const allowed = {
    '--config',
    '--store',
    '--workspace',
    '--model',
    '--profile',
    '--permission-mode',
    '--sandbox',
    '--no-sandbox',
    '--help',
    '-h',
  };
  if (positional.length != 1 ||
      images.isNotEmpty ||
      flags.keys.any((key) => !allowed.contains(key))) {
    throw const FormatException(
      'Unsupported argument for harness acp. See harness acp --help.',
    );
  }
  if (flags.containsKey('--model') && flags.containsKey('--profile')) {
    throw const FormatException('Choose either --model or --profile.');
  }
  if (flags.values.any((value) => value.trim().isEmpty)) {
    throw const FormatException('ACP option values must not be empty.');
  }
  if (flags['--permission-mode'] case final mode?) parsePermissionMode(mode);
}
