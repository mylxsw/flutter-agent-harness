import 'render.dart';
import 'slash.dart';
import '../inputs.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import '../command.dart';
import '../durable.dart';
import '../model.dart';
import '../policy.dart';
import '../policy_host.dart';
import '../questions.dart';
import '../rules.dart';
import '../runtime.dart';
import '../session.dart';
import '../transcript.dart';
import 'config.dart';
import 'host.dart';
import 'providers.dart';

part 'prompts.dart';
part 'commands.dart';

const commands = '''/help                         Show commands.
/model [PROFILE|PROVIDER/MODEL] List or switch models.
/provider [NAME]              List or switch providers.
/tier [safe|semi_auto|yolo]   Inspect or change permission tier.
/rules [list|revoke ID]       Inspect or revoke permissions.
/sessions                     List workspace sessions.
/new                          Start a fresh conversation.
/resume ID                    Open a workspace session.
/status                       Show session and usage.
/config                       Show effective configuration.
/compact [now]                Inspect or compact context.
/resolve CALL [--terminate]   Reconcile an interrupted effect.
/exit, /quit                  Leave harness.''';

class Repl {
  final Settings config;
  final Input input;
  final Directory workspace;
  late final store = SessionStore(config.store);
  DurableSession? session;
  late Json profile;
  late String tier;
  ModelClient? client;
  Cancellation? active;
  bool exiting = false;
  bool atPause = false, deferredPause = false;
  final forced = Completer<int>();
  Repl(this.config, this.input, this.workspace);
  Map<String, String> get env => config.host.environment;
  List<Json> get rows => session?.transcript.events ?? [];
  late final screen = Screen(config);
  void write(String s) => screen.write(s);
  void line(String s) => write('$s\n');
  String get modelName => "${profile['provider']}/${profile['model']}";
  List<Directory> get sessions => store
      .list()
      .where((dir) => Session.history(dir).first['workspace'] == workspace.path)
      .toList();
  DurableSession bind(Directory d) {
    deferredPause = false;
    return session = DurableSession(
      d,
      store: store,
      suppliedWorkspace: workspace,
    );
  }

  DurableSession ensure() => session ?? bind(store.create(workspace));
  void select(String spec, {bool startup = false}) {
    Json chosen;
    if (startup &&
        config.flags.containsKey('--profile') &&
        !config.profiles.containsKey(spec))
      throw FormatException('Unknown profile $spec.');
    if (spec.trim().isEmpty || spec.endsWith('/'))
      throw const FormatException('Expected a model ID or profile name.');
    if (spec == 'scripted') {
      chosen = {
        'provider': 'scripted',
        'model': 'scripted',
        'tier': 'safe',
        'stream': true,
      };
    } else if (config.profiles.containsKey(spec)) {
      final named = config.profiles[spec];
      chosen = {...defaults(named['provider'], env), ...named, 'profile': spec};
    } else if (spec.contains('/')) {
      final i = spec.indexOf('/');
      chosen = {
        ...defaults(spec.substring(0, i), env),
        'model': spec.substring(i + 1),
      };
    } else {
      if (startup) {
        final name =
            config.data['defaultProfile'] ??
            (config.profiles.length == 1 ? config.profiles.keys.single : null);
        final named = config.profiles[name];
        final provider =
            named?['provider'] ??
            providers.keys
                .where(
                  (n) => (env[defaults(n, env)['apiKeyEnv']] ?? '').isNotEmpty,
                )
                .firstOrNull;
        if (provider == null)
          throw FormatException('Unknown provider for model $spec.');
        chosen = {...defaults(provider, env), ...?named, 'model': spec};
      } else {
        chosen = {...profile, 'model': spec, 'profile': null};
      }
    }
    if (chosen['instructionsFile'] != null)
      chosen['instructionsFile'] = config.paths.absolute(
        chosen['instructionsFile'],
      );
    ModelClient? next;
    if (!startup ||
        config.flags.containsKey('--model') ||
        config.flags.containsKey('--profile') ||
        chosen['provider'] == 'scripted' ||
        (env[chosen['apiKeyEnv']] ?? '').isNotEmpty)
      next = config.host.clients.build(chosen, env);
    profile = chosen;
    client = next;
  }

  void open(String id) {
    final matches = sessions
        .where((d) => p.basename(d.path).startsWith(id))
        .toList();
    if (matches.isEmpty) {
      final other = store
          .list()
          .where((d) => p.basename(d.path) == id)
          .firstOrNull;
      if (other != null) {
        final path = Transcript.fold(Session.history(other)).workspace;
        throw FormatException(
          'Session $id belongs to workspace $path. Run harness there, or pass --workspace $path.',
        );
      }
    }
    if (matches.length != 1)
      throw FormatException(
        matches.isEmpty
            ? 'Unknown session $id.'
            : 'Ambiguous session: ${matches.map((d) => p.basename(d.path)).join(', ')}',
      );
    bind(matches.single);
    recoveryNotice();
  }

  void recoveryNotice() {
    final state = session?.transcript;
    if (state == null || state.pause != null) return;
    final interrupted = state.unfinished.lastOrNull;
    if (interrupted != null)
      line(
        "Turn ${interrupted['runId']} was interrupted; its recovery is recorded on the next message.",
      );
  }

  void interrupt() {
    final token = active;
    if (atPause && token == null) {
      deferredPause = true;
      input.interrupt();
      return;
    }
    if (token == null) {
      exiting = true;
      input.interrupt();
      return;
    }
    if (token.cancelled) {
      line('Forced exit.');
      if (!forced.isCompleted) forced.complete(130);
      return;
    }
    line('Cancelling ...');
    token.cancel();
    input.interrupt();
  }

  Future<int> run() async {
    final flags = config.flags;
    for (final warning in config.warnings) line(warning);
    String? inferred;
    var spec =
        flags['--profile'] ??
        flags['--model'] ??
        config.data['defaultProfile'] as String?;
    if (spec == null && config.profiles.length == 1)
      spec = config.profiles.keys.single;
    if (spec == null) {
      for (final n in providers.keys) {
        final d = defaults(n, env);
        if ((env[d['apiKeyEnv']] ?? '').isNotEmpty) {
          inferred = d['apiKeyEnv'];
          spec = "$n/${d['model']}";
          break;
        }
      }
    }
    if (spec == null)
      throw const FormatException(
        'no model configured. Run harness init, set OPENAI_API_KEY, ANTHROPIC_API_KEY or GEMINI_API_KEY, or start offline with harness --model scripted.',
      );
    select(spec, startup: true);
    tier = parseTier(flags['--tier'] ?? profile['tier']);
    if (flags['--session'] != null) {
      open(flags['--session']!);
    } else if (flags.containsKey('--resume')) {
      if (sessions.isEmpty) {
        line('No previous session for this workspace; starting a new one.');
      } else {
        bind(sessions.first);
        recoveryNotice();
      }
    }
    line(
      'harness 0.1.0\n  workspace  ${workspace.path}\n  session    ${session == null ? 'new session' : 'resumed session ${p.basename(session!.directory.path)} (${session!.transcript.starts.length} turns)'}\n  model      $modelName${inferred == null ? '' : ' (from $inferred, no config file)'}\n  tier       $tier\n  store      ${store.directory.path}\n  note       $isolationWarning\nType a message, or /help.',
    );
    if (client == null)
      line("Set ${profile['apiKeyEnv']} before sending a message.");
    for (final d in sessions) {
      final state = Transcript.fold(Session.history(d));
      if (state.pause != null && session?.directory.path != d.path)
        line(
          'Session ${p.basename(d.path)} has a paused turn (${state.pause!['reason']}). Type /resume ${p.basename(d.path)} to continue it.',
        );
      for (final call in state.unresolved)
        line(
          'Interrupted ${call['name']}. Open session ${p.basename(d.path)} and resolve it with /resolve ${call['toolCallId']}.',
        );
    }
    final sig = config.host.terminal.interrupts.listen((_) => interrupt());
    try {
      return await Future.any([loop(), forced.future]);
    } finally {
      await sig.cancel();
    }
  }

  Future<int> loop() async {
    while (!exiting) {
      try {
        if (!deferredPause && session?.transcript.pause != null) {
          atPause = true;
          try {
            await pause();
          } finally {
            atPause = false;
          }
          continue;
        }
        write('you> ');
        var msg = (await input.next())?.trim();
        if (msg == null) break;
        while (msg!.endsWith('\\')) {
          write('...> ');
          final next = await input.next();
          if (next == null) {
            exiting = true;
            break;
          }
          msg = '${msg.substring(0, msg.length - 1)}\n$next';
        }
        if (exiting) break;
        if (msg.isEmpty) continue;
        msg = config.redact(msg);
        if (msg.startsWith('/') && !msg.startsWith('//')) {
          await slash(msg);
        } else {
          deferredPause = false;
          await turn(msg.startsWith('//') ? msg.substring(1) : msg);
        }
      } on SessionBusy {
        line(
          'Session is being used by another process. Use /new or /sessions.',
        );
      } on UnknownEffect catch (e) {
        line(
          'Open session ${e.session} with /resume and resolve the interrupted effect with /resolve ${e.call}.',
        );
      } catch (e) {
        line('error: ${e is FormatException ? e.message : e}');
      }
    }
    line('Bye.');
    return 0;
  }

  Json get description => {
    'mode': profile['provider'] == 'scripted' ? 'scripted' : 'live',
    'provider': profile['provider'],
    'model': profile['model'],
    'profile': profile['profile'],
    'adapter': client?.adapter,
    'apiKeyVariable': profile['apiKeyEnv'],
    'stream': profile['stream'],
    'contextWindow': profile['contextWindow'] ?? 128000,
    'maxOutputTokens': profile['maxOutputTokens'] ?? 8192,
    if (profile['baseUrl'] != null) ...{
      'endpointOrigin': Uri.parse(profile['baseUrl']).origin,
      'endpointKind':
          Uri.parse(profile['baseUrl']).origin ==
              Uri.parse(providers[profile['provider']]!.$2).origin
          ? 'native'
          : 'gateway',
    },
  };
  PolicyOptions get policy => PolicyOptions(
    tier: tier,
    decide: approval,
    model: description,
    passEnv: Set<String>.from(config.data['policy']?['passEnv'] ?? []),
    block: Set<String>.from(config.data['policy']?['block'] ?? []),
  );
  (int, int) usage([String? turn]) {
    var incoming = 0, outgoing = 0;
    for (final row in rows.where((r) => turn == null || r['runId'] == turn)) {
      if (![
        'modelResponded',
        'modelAttemptAborted',
        'modelAttemptFailed',
      ].contains(row['type']))
        continue;
      incoming += row['usage']?['inputTokens'] as int? ?? 0;
      outgoing += row['usage']?['outputTokens'] as int? ?? 0;
    }
    return (incoming, outgoing);
  }

  Future<void> turn(
    String message, {
    String? requestId,
    bool resume = false,
    int? addTokens,
    int? addCost,
  }) async {
    client ??= config.host.clients.build(profile, env);
    final s = ensure();
    active = Cancellation();
    var partial = false, streamed = false;
    var command = '', previousProgress = -5000;
    void end() {
      if (partial) {
        write('\n');
        partial = false;
      }
    }

    Json? queued;
    try {
      final outcome = await s.submit(
        requestId ?? newId(),
        message,
        null,
        (_) async => false,
        client: client,
        cancel: active,
        policy: policy,
        resume: resume,
        outputReserve: profile['maxOutputTokens'],
        contextWindow: profile['contextWindow'],
        tokenBudget: profile['limits']?['turnTokens'],
        costLimit: micros(profile['limits']?['turnCost']),
        prices: profile['prices'] == null
            ? null
            : {...profile['prices'], 'key': modelName},
        addTokens: addTokens,
        addCost: addCost,
        promptQuestion: question,
        onDelta: (e) {
          if (!partial) write('\n');
          write(e['text']);
          partial = true;
          streamed = true;
        },
        onEvent: (e) {
          switch (e['type']) {
            case 'toolProposed':
              end();
              final args = e['arguments'] ?? {};
              if (e['name'] == 'run_command') {
                command = [args['executable'], ...args['args'] ?? []].join(' ');
                previousProgress = -5000;
              }
              line("  > ${e['name']} ${target(args)}");
            case 'compactionStarted':
              line('  (compacting context ...)');
            case 'compactionCommitted':
              line("  (context compacted: ${e['compactionId']})");
            case 'approvalRequested' || 'effectPreviewed':
              final diff = e['diff']?.toString().split('\n') ?? [];
              final limit =
                  config.data['ui']?['diffPreviewLines'] as int? ?? 40;
              for (final l in diff.take(limit)) line('    $l');
              if (diff.length > limit)
                line(
                  '    ... ${diff.length - limit} more lines; enter d for full diff.',
                );
            case 'approvalDecided':
              if (e['ruleId'] != null || e['grantId'] != null)
                line(
                  "Granted. Revoke with /rules revoke ${e['ruleId'] ?? e['grantId']}.",
                );
            case 'jobSpawned':
              line("    \$ $command (pid ${e['pid']})");
            case 'jobProgress':
              if (e['elapsedMs'] - previousProgress < 5000) break;
              previousProgress = e['elapsedMs'];
              line("    ... ${e['elapsedMs']} ms ${e['lastLine'] ?? ''}");
            case 'toolFinished':
              if (e['name'] == 'ask_user') input.interrupt();
              line("  < ${toolResult(e['result'])}");
            case 'modelAttemptFailed' || 'modelAttemptAborted':
              if (partial) {
                end();
                if (e['disposition'] == 'retry')
                  line('  (partial response discarded; retrying)');
                streamed = false;
              }
          }
        },
      );
      end();
      if (outcome.status == 'paused') return;
      if (outcome.status == 'cancelled') {
        line('Turn cancelled.');
      } else if (outcome.status != 'completed') {
        final reason =
            s.transcript.finishes[outcome.turnId]?['reason'] ??
            outcome.answer ??
            'unknown reason';
        line('error: turn ${outcome.status}: $reason');
      } else if (!streamed && outcome.answer != null)
        line(outcome.answer!);
      if (outcome.code == 0) queued = InputInbox(s.directory).queued;
      final (a, b) = usage(outcome.turnId);
      final (x, y) = usage();
      final prices = profile['prices'];
      final cost = prices == null
          ? ''
          : ', cost ${prices['currency']} ${((a * prices['inputPerMillion'] + b * prices['outputPerMillion']) / 1000000).toStringAsFixed(4)} (estimate)';
      line(
        a + b == 0
            ? '  usage: not reported by provider'
            : '  usage: $a in / $b out tokens (turn), ${x + y} total (session)$cost',
      );
    } finally {
      active = null;
      input.interrupt();
    }
    if (queued != null) {
      line("you (queued)> ${queued['text']}");
      await turn(queued['text'], requestId: queued['requestId']);
    }
  }

  int? micros(num? n) => n == null ? null : (n * 1000000).round();
}
