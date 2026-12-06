import 'src/app/args.dart';
import 'src/app/mode.dart';
import 'src/tui/run_tui.dart';
import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'src/app/host.dart';
import 'src/app/init.dart';
import 'src/app/config.dart';
import 'src/app/manage.dart';
import 'src/app/providers.dart';
import 'src/app/controller.dart';
import 'src/plain/repl.dart';
export 'src/app/host.dart';
export 'src/app/providers.dart' show ClientFactory;
export 'src/tui/run_tui.dart' show TuiUnavailable;

Future<int> runHarness(List<String> args) =>
    Harness(HarnessHost.io()).run(args);

class Harness {
  final HarnessHost host;
  final Future<int> Function(AgentController) tuiRunner;
  Harness(this.host, {this.tuiRunner = runTui});
  Future<int> run(List<String> args) async {
    Input? input;
    Settings? config;
    try {
      final (:flags, :positional) = parseArgs(args);
      if (flags.containsKey('--version')) {
        host.terminal.write('harness $harnessVersion\n');
        return 0;
      }
      if (flags.containsKey('--help') || flags.containsKey('-h')) {
        host.terminal.write(
          'harness [--plain] [--workspace DIR] [--store DIR] [--config FILE] [--model CONNECTION/MODEL | --model ALIAS | --profile ALIAS] [--tier TIER] [-c | --resume | --session ID]\n'
          'harness init [--provider NAME --model MODEL --name ALIAS --api-key-env VAR --base-url URL --stream on|off --tier TIER --default --force --non-interactive]\n'
          'harness connect list [--json] | connect add NAME --base-url URL [--protocol P] [--key-env VAR] [--models A,B] [--no-discovery] | connect remove NAME\n'
          'harness models [CONNECTION] [WORDS] [--refresh] [--json]\n'
          'harness config set default CONNECTION/MODEL|ALIAS | providers | config path | config show\n',
        );
        return 0;
      }
      if (flags.containsKey('--color') && flags.containsKey('--no-color') ||
          flags.containsKey('--default') && flags.containsKey('--no-default') ||
          flags.containsKey('--model') && flags.containsKey('--profile') ||
          [
                '--resume',
                '--session',
                '--continue',
              ].where(flags.containsKey).length >
              1)
        throw const FormatException('Conflicting options. See harness --help.');
      config = Settings(host, flags);
      if (['connect', 'models'].contains(positional.firstOrNull) ||
          positional.take(2).join(' ') == 'config set')
        return await manage(config, positional);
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
            config.redact(
              'Config: ${config.file.path} (${config.configSource})\nStore: ${config.store.path} (${config.storeSource})\n',
            ),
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
          final tui = useTui(
            host.terminal.inputIsTerminal,
            host.terminal.outputIsTerminal,
            flags.containsKey('--plain'),
            config.data['ui']?['mode'] ?? 'auto',
            host.environment['TERM'],
          );
          if (tui && !hasModel(config)) {
            // First run: choose a connection, then a model from its list.
            final l = config.lang;
            host.terminal.write(
              l(
                'No model is configured yet. Choose a connection; its models are fetched automatically.\n(Ctrl+D cancels. The offline demo is always available: harness --model scripted)\n\n',
                '还没有配置模型。先选一个连接，模型列表会自动获取。\n（Ctrl+D 取消。随时可以用 harness --model scripted 看离线演示）\n\n',
              ),
            );
            input = Input(host.terminal.lines);
            final sig = host.terminal.interrupts.listen((_) => input!.close());
            String? spec;
            try {
              spec = await initialize(
                config,
                input,
                setupFlags: const {},
                firstRun: true,
              );
            } on FormatException catch (e) {
              if (!e.message.startsWith('Setup cancelled')) rethrow;
              host.terminal.write(
                l(
                  '\nNothing changed. Run harness init when you are ready.\n',
                  '\n没有做任何修改。准备好后运行 harness init。\n',
                ),
              );
              return 0;
            } finally {
              await sig.cancel();
              await input.subscription.cancel();
              input = null;
            }
            if (spec == 'scripted') flags['--model'] = 'scripted';
            host.terminal.write('\n');
          }
          if (tui) {
            final controller = AgentController(config, workspace);
            try {
              return await tuiRunner(controller);
            } on TuiUnavailable {
              host.terminal.writeError(
                'TUI unavailable; using plain mode. Pass --plain to skip this check.\n',
              );
            }
          }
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

/// Whether a model is chosen already: by a flag or the configuration.
/// Without either, the full-screen UI starts with setup; plain mode still
/// infers a model from a key in the environment.
bool hasModel(Settings config) =>
    config.flags.containsKey('--model') ||
    config.flags.containsKey('--profile') ||
    config.configured;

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
