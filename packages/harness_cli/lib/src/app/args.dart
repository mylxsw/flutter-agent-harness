({Map<String, String> flags, List<String> positional}) parseArgs(
  List<String> args, {
  List<String>? imagePaths,
  bool rejectInvalid = true,
}) {
  final flags = <String, String>{}, positional = <String>[];
  const switches = {
    '--plain',
    '--sandbox',
    '--no-sandbox',
    '--standalone',
    '--local',
    '-p',
    '--resume',
    '--continue',
    '--color',
    '--no-color',
    '--help',
    '-h',
    '--version',
    '--default',
    '--no-default',
    '--force',
    '--non-interactive',
    '--json',
    '--refresh',
    '--no-discovery',
  };
  const values = {
    '--config',
    '--workspace',
    '--store',
    '--model',
    '--agent',
    '--permission-mode',
    '--schema',
    '--max-turns',
    '--budget-usd',
    '--session',
    '--profile',
    '--provider',
    '--api-key-env',
    '--stream',
    '--base-url',
    '--name',
    '--protocol',
    '--key-env',
    '--models',
    '--every',
    '--max-runs',
  };
  const graphValues = {
    '--id',
    '--manifest',
    '--strategy',
    '--pause-after-receipt',
    '--task',
    '--key',
    '--receipt',
    '--dispatch',
    '--no-effect-evidence',
  };
  const memoryValues = {'--id', '--revision', '--request'};
  final durableId = RegExp(r'^[0-9a-f]{32}$');
  var resumeWithId = false;
  for (var i = 0; i < args.length; i++) {
    final original = args[i], key = original.split('=').first;
    if (original == '--' &&
        (positional.take(2).join(' ') == 'mcp add' ||
            positional.take(2).join(' ') == 'schedule add' ||
            positional.firstOrNull == 'exec' ||
            flags.containsKey('-p'))) {
      positional.addAll(args.skip(i + 1));
      break;
    }
    if (original == '-c') {
      flags['--continue'] = 'true';
    } else if (original == '--resume' &&
        i + 1 < args.length &&
        durableId.hasMatch(args[i + 1])) {
      if (rejectInvalid && flags.containsKey('--session')) {
        throw const FormatException(
          'Choose either --resume ID or --session ID.',
        );
      }
      resumeWithId = true;
      flags['--session'] = args[++i];
    } else if (switches.contains(original) ||
        const {'--memory', '--interactive'}.contains(original) &&
            positional.firstOrNull == 'graph') {
      flags[original] = 'true';
    } else if (key == '--image' && imagePaths != null) {
      if (original.contains('=')) {
        imagePaths.add(original.substring(key.length + 1));
      } else if (i + 1 < args.length && !args[i + 1].startsWith('--')) {
        imagePaths.add(args[++i]);
      } else if (rejectInvalid) {
        throw const FormatException('Missing value for --image');
      }
    } else if (values.contains(key) ||
        positional.firstOrNull == 'graph' && graphValues.contains(key) ||
        positional.firstOrNull == 'memory' && memoryValues.contains(key)) {
      if (key == '--session' && rejectInvalid && resumeWithId) {
        throw const FormatException(
          'Choose either --resume ID or --session ID.',
        );
      }
      if (original.contains('=')) {
        flags[key] = original.substring(key.length + 1);
      } else if (i + 1 < args.length && !args[i + 1].startsWith('--')) {
        flags[key] = args[++i];
      } else if (rejectInvalid) {
        throw FormatException('Missing value for $key');
      }
    } else if (original.startsWith('-')) {
      if (rejectInvalid) {
        throw const FormatException('Unknown option. See harness --help.');
      }
    } else {
      positional.add(original);
    }
  }
  if (rejectInvalid &&
      flags.containsKey('--sandbox') &&
      flags.containsKey('--no-sandbox')) {
    throw const FormatException('Choose either --sandbox or --no-sandbox.');
  }
  return (flags: flags, positional: positional);
}
