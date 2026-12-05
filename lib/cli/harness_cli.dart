import 'args.dart';
import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'host.dart';
import 'init.dart';
import 'config.dart';
import 'providers.dart';
import 'repl.dart';
export 'host.dart';

class Harness {
  final HarnessHost host;
  Harness(this.host);
  Future<int> run(List<String> args) async {
    Input? input;
    Settings? config;
    try {
      final (:flags, :positional) = parseArgs(args);
      if (flags.containsKey('--version')) {
        host.terminal.write('harness 0.1.0\n');
        return 0;
      }
      if (flags.containsKey('--help') || flags.containsKey('-h')) {
        host.terminal.write(
          'harness [--workspace DIR] [--store DIR] [--config FILE] [--model SPEC | --profile NAME] [--tier TIER] [--resume | --session ID]\nharness init [--provider NAME --model MODEL --name PROFILE --api-key-env VAR --base-url URL --stream on|off --tier TIER --default --force --non-interactive]\nharness providers | config path | config show\n',
        );
        return 0;
      }
      if (flags.containsKey('--color') && flags.containsKey('--no-color') ||
          flags.containsKey('--default') && flags.containsKey('--no-default') ||
          flags.containsKey('--model') && flags.containsKey('--profile') ||
          flags.containsKey('--resume') && flags.containsKey('--session'))
        throw const FormatException('Conflicting options. See harness --help.');
      config = Settings(host, flags);
      switch (positional.join(' ')) {
        case 'providers':
          for (final name in providers.keys) {
            host.terminal.write(
              config.redact(
                '${jsonEncode(describeProvider(name, host.environment))}\n',
              ),
            );
          }
        case 'config path':
          host.terminal.write(
            'Config: ${config.file.path} (${config.configSource})\nStore: ${config.store.path} (${config.storeSource})\n',
          );
        case 'config show':
          host.terminal.write('${config.show()}\n');
        case 'init':
          input = Input(host.terminal.lines);
          final sig = host.terminal.interrupts.listen((_) => input!.close());
          try {
            await initialize(config, input);
          } finally {
            await sig.cancel();
          }
        case '':
          final workspace = Directory(
            Directory(
              config.paths.absolute(flags['--workspace'] ?? host.cwd.path),
            ).resolveSymbolicLinksSync(),
          );
          final root = canonical(config.store);
          if (p.equals(workspace.path, root) ||
              p.isWithin(workspace.path, root))
            throw FormatException(
              'The session store $root is inside the workspace ${workspace.path}. Pass --store DIR.',
            );
          input = Input(host.terminal.lines);
          return await Repl(config, input, workspace).run();
        default:
          throw const FormatException('Unknown command. See harness --help.');
      }
      return 0;
    } catch (e) {
      final message = e is FormatException
          ? e.message
          : e is TypeError
          ? 'Invalid configuration field type.'
          : e.toString();
      host.terminal.writeError(
        'error: ${config?.redact(message) ?? message}\n',
      );
      return 1;
    } finally {
      await input?.subscription.cancel();
    }
  }
}

String canonical(Directory directory) {
  var ancestor = directory.absolute;
  while (!ancestor.existsSync()) {
    if (ancestor.parent.path == ancestor.path)
      throw const FormatException('Invalid store path.');
    ancestor = ancestor.parent;
  }
  return p.normalize(
    p.join(
      ancestor.resolveSymbolicLinksSync(),
      p.relative(directory.absolute.path, from: ancestor.path),
    ),
  );
}
