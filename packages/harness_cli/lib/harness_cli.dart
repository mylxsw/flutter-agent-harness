import 'src/acp/command.dart';
import 'src/app/args.dart';
import 'src/app/exec_command.dart';
import 'src/app/doctor.dart';
import 'src/app/hook_commands.dart';
import 'src/app/mode.dart';
import 'src/tui/run_tui.dart';
import 'dart:convert';
import 'dart:io';
import 'src/app/host.dart';
import 'src/app/graph_command.dart';
import 'src/app/memory_command.dart';
import 'src/app/init.dart';
import 'src/app/config.dart';
import 'src/app/manage.dart';
import 'src/app/mcp_command.dart';
import 'src/app/providers.dart';
import 'src/app/controller.dart';
import 'src/plain/repl.dart';
import 'src/daemon/client.dart';
export 'src/app/host.dart';
export 'src/app/providers.dart' show ClientFactory;
export 'src/tui/run_tui.dart' show TuiUnavailable;

Future<int> runHarness(List<String> args) =>
    Harness(HarnessHost.io(), daemon: true).run(args);

class Harness {
  final HarnessHost host;
  final Future<int> Function(AgentController) tuiRunner;
  final bool daemon;
  Harness(this.host, {this.tuiRunner = runTui, this.daemon = false});
  Future<int> run(List<String> args) async {
    Input? input;
    Settings? config;
    try {
      final images = <String>[];
      final (:flags, :positional) = parseArgs(args, imagePaths: images);
      if (positional.firstOrNull == 'acp') {
        validateAcpArgs(flags, positional, images);
        if (flags.containsKey('--help') || flags.containsKey('-h')) {
          host.terminal.write('$acpUsage\n');
          return 0;
        }
        config = Settings(host, flags);
        return await runAcp(config);
      }
      if (flags.containsKey('--version')) {
        host.terminal.write('harness $harnessVersion\n');
        return 0;
      }
      if (flags.containsKey('--help') || flags.containsKey('-h')) {
        host.terminal.write(
          'harness [--plain] [--standalone] [--workspace DIR] [--store DIR] [--config FILE] [--agent NAME] [--model CONNECTION/MODEL | --model ALIAS | --profile ALIAS] [--permission-mode MODE] [--sandbox | --no-sandbox] [--image FILE] [-c | --resume [ID] | --session ID]\n'
          'harness exec | -p [--local] [--json] [--schema FILE] [--sandbox | --no-sandbox] [--max-turns N] [--budget-usd USD] [--permission-mode MODE] [--session ID | -c] [PROMPT]\n'
          '$acpUsage\n'
          'harness agents\n'
          'harness daemon serve|status|stop [--store DIR]\n'
          'harness tasks [list]|status ID|cancel ID|approve ID REQUEST [OPTION]|merge ID REVIEWED_TREE --session ID [--store DIR]\n'
          'harness schedule list|add --every SECONDS --max-runs N PROMPT|pause ID|delete ID [--workspace DIR] [--store DIR]\n'
          'harness doctor [--json] [--workspace DIR] [--config FILE] [--store DIR] [--model MODEL | --profile ALIAS]\n'
          'harness hooks list | hooks trust FINGERPRINT\n'
          'harness init [--provider NAME --model MODEL --name ALIAS --api-key-env VAR --base-url URL --stream on|off --permission-mode MODE --default --force --non-interactive]\n'
          'harness connect list [--json] | connect add NAME --base-url URL [--protocol P] [--key-env VAR] [--models A,B] [--no-discovery] | connect remove NAME\n'
          'harness mcp list | add NAME URL|COMMAND [ARGS] [--key-env VAR] | test NAME | remove NAME | trust NAME FINGERPRINT\n'
          'harness models [CONNECTION] [WORDS] [--refresh] [--json]\n'
          'harness graph run|status|resume|resolve --id ID --store DIR [--manifest FILE] [--strategy MODE] [--interactive] [--memory [--workspace DIR]] [--model MODEL | --profile ALIAS]\n'
          'harness memory remember|recall|correct|forget|replay|derive|maintain --session ID [--workspace DIR] [--store DIR]\n'
          'harness config set default CONNECTION/MODEL|ALIAS | providers | config path | config show\n'
          'Permission modes: default, acceptEdits, plan, bypassPermissions.\n',
        );
        return 0;
      }
      if ((flags.containsKey('-p') ||
              positional.take(2).join(' ') != 'schedule add') &&
          (flags.containsKey('--every') || flags.containsKey('--max-runs'))) {
        throw const FormatException(
          'Use --every and --max-runs with schedule add.',
        );
      }
      final standalone =
          flags.containsKey('--standalone') || flags.containsKey('--agent');
      if (positional.firstOrNull == 'exec' || flags.containsKey('-p')) {
        final words =
            positional.firstOrNull == 'exec' && !flags.containsKey('-p')
            ? positional.skip(1).toList()
            : positional;
        return await (daemon &&
                !standalone &&
                !flags.containsKey('--local') &&
                Settings(host, flags).expertRoutes.isEmpty
            ? runDaemonExec(host, flags, words, images)
            : runExec(host, flags, words, images));
      }
      if (positional.firstOrNull == 'task' ||
          positional.firstOrNull == 'tasks') {
        final action = positional.skip(1).toList();
        return await runTaskCommand(
          host,
          flags,
          positional.singleOrNull == 'tasks' ? ['list'] : action,
        );
      }
      if (positional.firstOrNull == 'schedule') {
        return await runScheduleCommand(
          host,
          flags,
          positional.skip(1).toList(),
          images,
        );
      }
      if (positional.firstOrNull == 'daemon') {
        return await daemonCommand(host, flags, positional.skip(1).toList());
      }
      if (flags.containsKey('--local')) {
        throw const FormatException('Use --local with exec or -p.');
      }
      if (positional.firstOrNull == 'doctor') {
        return await runDoctor(
          host,
          flags,
          positional,
          hasImages: images.isNotEmpty,
        );
      }
      if (const [
        '--schema',
        '--max-turns',
        '--budget-usd',
      ].any(flags.containsKey)) {
        throw const FormatException('Use exec or -p with execution options.');
      }
      if (images.isNotEmpty &&
          (positional.isNotEmpty || flags.containsKey('--resume'))) {
        throw const FormatException(
          'Use --image with a new prompt in an interactive session',
        );
      }
      if (positional.firstOrNull == 'graph') {
        return await runGraphCommand(host, flags, positional);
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
      if (positional.firstOrNull == 'hooks') {
        manageHooks(
          config,
          commandWorkspace(config),
          positional.skip(1).toList(),
        );
        return 0;
      }
      if (positional.firstOrNull == 'mcp') {
        final workspace = Directory(
          config.paths.absolute(flags['--workspace'] ?? host.cwd.path),
        ).resolveSymbolicLinksSync();
        await mcpCommand(
          config,
          workspace,
          positional.skip(1).toList(),
          (line) => host.terminal.write('$line\n'),
        );
        return 0;
      }
      if (positional.firstOrNull == 'memory') {
        return await runMemoryCommand(config, positional);
      }
      if (['connect', 'models'].contains(positional.firstOrNull) ||
          positional.take(2).join(' ') == 'config set')
        return await manage(config, positional);
      switch (positional.join(' ')) {
        case 'agents':
          for (final agent in config.agents.values) {
            host.terminal.write(
              config.redact('${agent.name}  ${agent.model}\n'),
            );
          }
        case 'providers':
          for (final name in providers.keys) {
            host.terminal.write(
              config.redact('${jsonEncode(describeProvider(name))}\n'),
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
          input = Input.of(host.terminal);
          final setup = await _runSetup(config, input);
          return setup.terminated ? 143 : 0;
        case '':
          final workspace = commandWorkspace(config);
          final remote = daemon && !standalone && config.expertRoutes.isEmpty
              ? daemonSessions(config)
              : null;
          final tui = useTui(
            host.terminal.inputIsTerminal,
            host.terminal.outputIsTerminal,
            flags.containsKey('--plain'),
            config.data['ui']?['mode'] ?? 'auto',
            host.environment['TERM'],
          );
          // Nothing configured: the full-screen UI opens with setup over the
          // offline demo, so nothing is saved unless a model is chosen.
          final firstRun = tui && !hasModel(config);
          if (firstRun) flags['--model'] = 'scripted';
          if (tui) {
            final controller =
                AgentController(config, workspace, connectSession: remote)
                  ..pendingImagePaths = images
                  ..setupPending = firstRun
                  ..startupNote = firstRun
                      ? config.lang(
                          'No model is configured yet. Choose a connection to get started.',
                          '还没有可用的模型。请先选择一个连接。',
                        )
                      : null;
            try {
              return await tuiRunner(controller);
            } on TuiUnavailable {
              host.terminal.writeError(
                'TUI unavailable; using plain mode. Pass --plain to skip this check.\n',
              );
            } finally {
              await controller.close();
            }
          }
          input = Input.of(host.terminal);
          if (!hasModel(config) &&
              host.terminal.inputIsTerminal &&
              host.terminal.outputIsTerminal) {
            final setup = await _runSetup(config, input, firstRun: true);
            if (setup.terminated) return 143;
            if (setup.model == 'scripted') flags['--model'] = 'scripted';
          }
          final repl = Repl(config, input, workspace, connectSession: remote)
            ..pendingImagePaths = images;
          try {
            return await repl.run();
          } finally {
            await repl.close();
          }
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
      final (:flags, :positional) = parseArgs(
        args,
        imagePaths: [],
        rejectInvalid: false,
      );
      if (positional.firstOrNull == 'doctor' && !flags.containsKey('-p')) {
        return doctorArgumentError(host.terminal, flags.containsKey('--json'));
      }
      if (flags.containsKey('--json') &&
          (flags.containsKey('-p') || positional.firstOrNull == 'exec')) {
        return execArgumentError(
          host.terminal,
          config?.redact(message) ?? message,
        );
      }
      host.terminal.writeError(
        'error: ${config?.redact(message) ?? message}\n',
      );
      return 1;
    } finally {
      await input?.subscription.cancel();
    }
  }

  Future<({String? model, bool terminated})> _runSetup(
    Settings config,
    Input input, {
    bool firstRun = false,
  }) async {
    final terminal = host.terminal;
    var terminated = false;
    final signals = terminal is IoTerminal
        ? terminal.signals.listen((signal) {
            if (signal == ProcessSignal.sigterm) {
              terminated = true;
              input.discardPending();
            }
            input.close();
          })
        : terminal.interruptEvents.listen((_) => input.close());
    String? model;
    try {
      model = await input.session(
        () => initialize(config, input, firstRun: firstRun),
      );
    } catch (_) {
      // Closing input on SIGTERM can make setup throw a cancellation error.
      // Input.session has already restored the terminal before we handle it.
      if (!terminated) rethrow;
    } finally {
      await signals.cancel();
    }
    return (model: model, terminated: terminated);
  }
}

/// Whether a model is chosen already: by a flag or the configuration.
/// Without either, the terminal starts with setup.
bool hasModel(Settings config) =>
    config.flags.containsKey('--agent') ||
    config.flags.containsKey('--model') ||
    config.flags.containsKey('--profile') ||
    config.defaultModel != null ||
    config.aliases.length == 1 ||
    config.favorites.isNotEmpty;
