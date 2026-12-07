import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/durable.dart';
import 'package:flutter_agent_harness/credential_redaction.dart';
import 'providers.dart';
import 'constraints.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:flutter_agent_harness/transcript.dart';
import 'scripted_stream.dart';
import 'package:flutter_agent_harness/inputs.dart';
import 'package:flutter_agent_harness/questions.dart';
import 'policy_cli.dart';
import 'package:flutter_agent_harness/command.dart';

// The inactive sender has no access to the receiving CLI's capability
// configuration or in-memory credentials. Hand structured calls to it live.
final _structuredMcpInput = RegExp(
  r'^\s*mcp\s+call\s+\S+\s+\S+\s+(?:[{\["]|-?\d|true\b|false\b|null\b)',
);

bool _requiresLiveInput(String text) {
  if (_structuredMcpInput.hasMatch(text)) return true;
  try {
    final payload = jsonDecode(text);
    return jsonEncode(redactCredentialPayload(payload)) != jsonEncode(payload);
  } on FormatException {
    return false;
  }
}

Future<void> main(List<String> args) async {
  try {
    if (args.isEmpty)
      throw FormatException(
        'Choose new, list, show, events, send, cancel or resolve',
      );
    final options = <String, String>{};
    final nested = [
      'policy',
      'rules',
      'compaction',
      'inputs',
      'budget',
    ].contains(args.first);
    for (var i = nested ? 2 : 1; i < args.length; i++) {
      final key = args[i];
      if ([
        '--pin',
        '--resume',
        '--interrupt',
        '--wait',
        '--steer',
        '--queue',
        '--decline',
        '--show-deltas',
        '--follow',
        '--stop-after-run',
        '--prefix',
        '--all',
        '--mechanical',
        '--dry-run',
        '--non-interactive',
        '--terminate',
      ].contains(key)) {
        options[key] = 'true';
        continue;
      }
      if (![
            '--tokens',
            '--cost',
            '--cost-budget',
            '--price-table',
            '--add-cost',
            '--stall-repeat',
            '--deadline',
            '--extend',
            '--time-limit',
            '--token-count',
            '--instructions-file',
            '--stream-idle-timeout',
            '--question-timeout',
            '--disable-tool',
            '--on-question',
            '--context-window',
            '--compaction',
            '--input',
            '--source',
            '--visibility',
            '--token-budget',
            '--add-tokens',
            '--question',
            '--choice',
            '--text',
            '--delta-log',
            '--stream',
            '--max-output-tokens',
            '--store',
            '--workspace',
            '--session',
            '--id',
            '--after',
            '--request-id',
            '--call',
            '--message',
            '--model',
            '--provider',
            '--decision',
            '--tier',
            '--role',
            '--policy-home',
            '--pass-env',
            '--block',
            '--tool',
            '--path',
            '--command',
            '--args',
            '--cwd',
            '--effect',
            '--rule',
            '--grant',
            '--arguments',
            '--with-rule',
            '--turn',
            '--set',
          ].contains(key) ||
          i + 1 >= args.length)
        throw FormatException('Invalid option $key');
      options[key] = args[++i];
    }
    String need(String key) =>
        options[key] ?? (throw FormatException('Missing $key'));
    final store = options['--store'] == null
        ? null
        : SessionStore(Directory(need('--store')));
    final action = args.first;
    if (await policyAction(
      action,
      nested ? args.skip(1).firstOrNull : null,
      options,
      store,
    ))
      return;
    if (action == 'providers') {
      for (final provider in providers.keys)
        print(jsonEncode(describeProvider(provider)));
      return;
    }
    if (action == 'new') {
      final dir = (store ?? (throw FormatException('Missing --store'))).create(
        Directory(need('--workspace')),
      );
      print(Session.history(dir).first['sessionId']);
      return;
    }
    if (action == 'list') {
      for (final d
          in (store ?? (throw FormatException('Missing --store'))).list()) {
        final s = Transcript.fold(Session.history(d));
        if (s.events.isEmpty) continue;
        final run = s.starts.values.lastOrNull;
        final status = run == null
            ? 'none'
            : s.finishes[run['runId']]?['status'] ??
                  (s.pause != null ? 'paused' : null) ??
                  (SessionWriter.active(d) ? 'active' : 'interrupted');
        print(
          jsonEncode({
            'sessionId': s.events.first['sessionId'],
            'workspace': s.workspace,
            'turns': s.starts.length,
            'status': status,
            if (s.pause != null) 'pauseReason': s.pause!['reason'],
            'unresolved': s.unresolved.length,
          }),
        );
      }
      return;
    }
    final dir = options['--session'] != null
        ? Directory(need('--session'))
        : (store ?? (throw FormatException('Missing --store'))).resolveId(
            need('--id'),
          );
    final session = DurableSession(
      dir,
      store: store,
      suppliedWorkspace: options['--workspace'] == null
          ? null
          : Directory(need('--workspace')),
    );
    var request = options['--request-id'] ?? newId();
    final inbox = InputInbox(dir);
    if (action == 'inputs') {
      if (args[1] == 'discard') {
        print(jsonEncode(await inbox.discard(need('--input'), request)));
        return;
      }
      for (final e in session.transcript.events.where(
        (e) => e['type'] == 'inputReceived',
      ))
        print(jsonEncode(e));
      return;
    }
    if (action == 'inject' ||
        action == 'send' &&
            (options.containsKey('--steer') ||
                options.containsKey('--queue'))) {
      final kind = action == 'inject'
          ? 'context'
          : options.containsKey('--steer')
          ? 'steer'
          : 'queue';
      final visibility = options['--visibility'] ?? 'model';
      if (!['host', 'model'].contains(visibility))
        throw FormatException('Invalid visibility');
      final row = await inbox.send({
        'kind': kind,
        if (options.containsKey('--interrupt')) 'interrupt': true,
        'requestId': request,
        'text': need(kind == 'context' ? '--text' : '--message'),
        if (kind == 'context') ...{
          'visibility': visibility,
          'source': need('--source'),
          'pin': options.containsKey('--pin'),
        },
      }, requiresLiveReceiver: _requiresLiveInput);
      print(
        kind == 'steer'
            ? 'Steer accepted as input ${row['inputId']} for turn ${row['runId']}'
            : kind == 'queue'
            ? 'Queued request $request as input ${row['inputId']}'
            : jsonEncode(row),
      );
      if (kind == 'queue' &&
          options.containsKey('--wait') &&
          row['runId'] != null) {
        String? queuedTurn;
        await for (final event in SessionFeed(dir).events(follow: true)) {
          if (event['type'] == 'runStarted' && event['requestId'] == request)
            queuedTurn = event['runId'];
          if (queuedTurn != null &&
              event['runId'] == queuedTurn &&
              ['runPaused', 'runFinished'].contains(event['type'])) {
            exitCode = event['type'] == 'runPaused'
                ? (event['reason'] == 'awaitingAnswer' ? 8 : 7)
                : session
                      .duplicate(
                        session.transcript,
                        request,
                        need('--message'),
                        active: false,
                      )!
                      .code;
            break;
          }
          if (event['type'] == 'inputDiscarded' &&
              event['inputId'] == row['inputId']) {
            exitCode = 1;
            break;
          }
        }
        return;
      }
      if (kind != 'queue' ||
          row['runId'] != null ||
          session.transcript.pause != null)
        return;
    }
    switch (action) {
      case 'events':
        await for (final line in SessionFeed(dir).lines(
          after: int.parse(options['--after'] ?? '0'),
          follow: options.containsKey('--follow'),
        )) {
          stdout.add(utf8.encode(line));
          if (options.containsKey('--stop-after-run') &&
              jsonDecode(line)['type'] == 'runFinished')
            break;
        }
      case 'show':
        final state = session.transcript;
        for (final event in state.events) print('History ${jsonEncode(event)}');
        if (!SessionWriter.active(dir)) {
          for (final run in state.unfinished) {
            // An unanswered approval is a pause, not an interruption: the
            // next send asks for it again and nothing runs until answered.
            final awaiting = state.awaitingApproval(run['runId']);
            print(
              state.pause?['runId'] == run['runId']
                  ? 'Paused turn ${run['runId']}: ${state.pause!['reason']}'
                  : awaiting.isNotEmpty
                  ? 'Paused turn ${run['runId']}: awaitingApproval'
                  : 'Interrupted turn ${run['runId']}',
            );
            for (final call in awaiting)
              print('Awaiting approval: ${call['arguments']['path']}');
          }
        }
        for (final call in state.unresolved) {
          if (isCommandTool(call['name'])) {
            final spawn = state.spawnFor(call['toolCallId']),
                args = call['arguments'];
            final alive = commandObservation(spawn)['processAlive'];
            final target = call['name'] == 'run_shell'
                ? jsonEncode(args['command'])
                : "${args['executable']} ${jsonEncode(args['args'] ?? [])}";
            print(
              'Unresolved command: $target (${spawn == null ? 'no pid recorded' : 'pid ${spawn['pid']}, ${alive == true
                        ? 'alive'
                        : alive == false
                        ? 'exited'
                        : alive}'})',
            );
            continue;
          }
          if (state.workspace == null && session.suppliedWorkspace == null) {
            print(
              'Unresolved write: ${call['arguments']['path']} (supply --workspace to inspect current version)',
            );
            continue;
          }
          final versions = session.observation(call, session.files(state));
          print(
            'Unresolved write: ${call['arguments']['path']} (expected ${versions['expectedVersion']}, proposed ${versions['proposedVersion']}, now ${versions['observedVersion']})',
          );
        }
      case 'resolve':
        print(
          jsonEncode(
            await session.reconcile(
              need('--call'),
              request,
              terminate: options.containsKey('--terminate'),
            ),
          ),
        );
      case 'compaction':
        for (final row in session.transcript.events.where(
          (r) =>
              ['compactionCommitted', 'compactionFailed'].contains(r['type']) &&
              (options['--compaction'] == null ||
                  options['--compaction'] == r['compactionId']),
        ))
          print(jsonEncode(row));
      case 'budget':
        if (args[1] == 'set') {
          print(
            jsonEncode(
              await session.setBudget(
                request,
                integerOption(options, '--tokens'),
                micros(options['--cost']),
                pricesFor(options),
              ),
            ),
          );
        } else if (args[1] == 'show') {
          print(
            jsonEncode(
              session.transcript.events
                      .where((e) => e['scope'] == 'session')
                      .lastOrNull ??
                  {},
            ),
          );
        } else {
          throw FormatException('Choose budget set or show');
        }
      case 'context' || 'compact':
        print(
          jsonEncode(
            await session.inspectContext(
              integerOption(options, '--context-window') ?? 128000,
              integerOption(options, '--max-output-tokens') ?? 8192,
              policyOptions(options),
              compact: action == 'compact',
              dryRun: options.containsKey('--dry-run'),
              summarizer:
                  action == 'compact' &&
                      !options.containsKey('--mechanical') &&
                      !options.containsKey('--dry-run')
                  ? (options['--model'] == 'live'
                        ? nativeClient(options['--provider'], options)
                        : ScriptedStream())
                  : null,
            ),
          ),
        );
      case 'usage':
        final totals = <String, int>{};
        for (final row in session.transcript.events.where(
          (r) =>
              [
                'modelResponded',
                'modelAttemptFailed',
                'modelAttemptAborted',
              ].contains(r['type']) &&
              r['usage'] != null,
        )) {
          final usage = row['usage'];
          final value =
              (usage['inputTokens'] as int? ?? 0) +
              (usage['outputTokens'] as int? ?? 0);
          totals.update(row['runId'], (n) => n + value, ifAbsent: () => value);
        }
        print(
          jsonEncode({
            'turns': totals,
            'tokens': totals.values.fold(0, (a, b) => a + b),
            'bound': 'estimate',
          }),
        );
      case 'questions':
        for (final q in questions(session.transcript.events).where(
          (q) => options.containsKey('--all') || q['status'] == 'pending',
        ))
          print(jsonEncode(q));
      case 'answer':
        print(
          jsonEncode(
            await session.answer(
              need('--question'),
              request,
              choice: options['--choice'],
              text: options['--text'],
              decline: options.containsKey('--decline'),
            ),
          ),
        );
        if (options.containsKey('--resume')) {
          await main([
            'resume',
            '--session',
            dir.path,
            if (store != null) ...['--store', store.directory.path],
            for (final key in ['--provider', '--model', '--decision'])
              if (options[key] != null) ...[key, options[key]!],
          ]);
        }
      case 'cancel':
        final turn = session.transcript.pause != null
            ? await session.cancelPaused(request)
            : session.cancel(request);
        print(
          turn == null ? 'No active turn' : 'Cancel requested for turn $turn',
        );
      case 'send' || 'resume':
        var resume = action == 'resume';
        if (resume) {
          final state = session.transcript;
          final snapshot = state.events
              .where(
                (e) =>
                    e['type'] == 'configSnapshot' &&
                    e['runId'] == state.pause?['runId'],
              )
              .lastOrNull;
          final saved = snapshot?['model'];
          if (saved != null) {
            options['--model'] ??= saved['mode'];
            for (final (flag, field) in [
              ('--provider', 'provider'),
              ('--stream', 'stream'),
              ('--context-window', 'contextWindow'),
              ('--max-output-tokens', 'maxOutputTokens'),
            ]) {
              if (saved[field] != null)
                options[flag] ??= saved[field].toString();
            }
          }
        }
        var task = resume ? '' : need('--message');
        final disabled = (options['--disable-tool'] ?? '')
            .split(',')
            .where((s) => s.isNotEmpty)
            .toSet();
        if (disabled.difference({'ask_user', 'history_search'}).isNotEmpty)
          throw FormatException(
            'Only ask_user and history_search can be disabled',
          );
        final questionTimeout = options['--question-timeout'] == null
            ? null
            : parseDuration(options['--question-timeout']!);
        final decision = options['--decision'] ?? 'prompt';
        if (!['prompt', 'approve', 'deny'].contains(decision))
          throw FormatException('Invalid decision');
        final mode = options['--model'] ?? 'scripted';
        final client = mode == 'live'
            ? nativeClient(options['--provider'], options)
            : mode == 'scripted-stream'
            ? ScriptedStream()
            : null;
        if (!['live', 'scripted-stream', 'scripted'].contains(mode))
          throw FormatException('Unknown model $mode');
        final Model? model = client == null ? longTask : null;
        final token = Cancellation();
        final signal = Platform.isWindows
            ? null
            : ProcessSignal.sigint.watch().listen((_) => token.cancel());
        StreamIterator<String>? input;
        final term = Platform.isWindows
            ? null
            : ProcessSignal.sigterm.watch().listen((_) => token.cancel());
        final crash = Platform.environment['HARNESS_TEST_EXIT_AFTER'];
        var warned = false;
        try {
          while (true) {
            final result = await session.submit(
              request,
              task,
              model,
              (_) async => false,
              client: client,
              resume: resume,
              disabled: disabled,
              questionTimeout: questionTimeout,
              promptQuestion:
                  options.containsKey('--non-interactive') ||
                      options['--on-question'] == 'pause'
                  ? null
                  : (q) async {
                      final choices = q['options'] as List? ?? [];
                      print(q['question']);
                      for (final (i, opt) in choices.indexed) {
                        print('${i + 1}. ${opt['label']}');
                      }
                      input ??= StreamIterator(
                        stdin
                            .transform(utf8.decoder)
                            .transform(const LineSplitter()),
                      );
                      while (await input!.moveNext()) {
                        final value = input!.current.trim();
                        if (value == 'decline') return {'decline': true};
                        if (choices.isEmpty && value.isNotEmpty)
                          return {'text': value};
                        final index = int.tryParse(value);
                        if (index != null &&
                            index >= 1 &&
                            index <= choices.length)
                          return {'choice': choices[index - 1]['id']};
                        if (choices.any((o) => o['id'] == value))
                          return {'choice': value};
                        print('Enter an option number or decline.');
                      }
                      return null;
                    },
              costLimit: micros(options['--cost-budget']),
              addCost: micros(options['--add-cost']),
              prices: pricesFor(options),
              deadline: deadlineOption(options),
              stallRepeat: integerOption(options, '--stall-repeat', minimum: 2),
              contextWindow: integerOption(options, '--context-window'),
              tokenBudget: integerOption(options, '--token-budget'),
              outputReserve: integerOption(options, '--max-output-tokens'),
              addTokens: integerOption(options, '--add-tokens'),
              policy: policyOptions(
                options,
                decide: (event) async {
                  final command = isCommandTool(event['name']);
                  if (event['diff'] != null) print(event['diff']);
                  final resource = event['resource'],
                      offers = event['offers'] as List;
                  final summary = switch (resource['kind']) {
                    'shell' => jsonEncode(resource),
                    'command' =>
                      "command ${resource['executable']} ${jsonEncode(resource['argsPrefix'])} in cwd ${resource['cwd']}",
                    _ => "file ${resource['path']}",
                  };
                  if (decision != 'prompt')
                    return decision == 'approve' ? 'once' : 'deny';
                  print(
                    "Approval required\n  Principal: agent (role: ${event['role']})\n  Tool: ${event['name']}@1 (${command ? 'exec' : 'write'})\n  Resource: $summary\n  Tier: ${event['tier']}",
                  );
                  final scopeText = command
                      ? 'executable ${resource['resolved']}, arguments starting with ${jsonEncode(resource['argsPrefix'])}, cwd ${resource['cwd']}'
                      : 'exact path ${resource['path']}';
                  print('  [y] once: this call only');
                  if (offers.contains('session'))
                    print('  [s] session: allow $scopeText in this session');
                  if (offers.contains('workspace'))
                    print(
                      '  [a] always in workspace ${event['workspace']}: allow $scopeText until revoked. Saved in ${event['ruleStore']}. Revoke with rules revoke --rule <id>.',
                    );
                  print(
                    "Approve this ${command ? 'command' : 'change'}? [y/N${offers.contains('session') ? '/s' : ''}${offers.contains('workspace') ? '/a' : ''}/cancel]",
                  );
                  input ??= StreamIterator(
                    stdin
                        .transform(utf8.decoder)
                        .transform(const LineSplitter()),
                  );
                  if (!await input!.moveNext()) return 'deny';
                  final answer = switch (input!.current.trim().toLowerCase()) {
                    'y' || 'yes' || 'approve' => 'once',
                    's' || 'session' => 'session',
                    'a' || 'always' => 'workspace',
                    'cancel' => 'cancel',
                    _ => 'deny',
                  };
                  if (answer == 'cancel') token.cancel();
                  if (['session', 'workspace'].contains(answer) &&
                      !offers.contains(answer))
                    print('Option not offered; denied.');
                  return answer;
                },
              ),
              cancel: token,
              logDeltas: options['--delta-log'] != 'off',
              onDelta: options.containsKey('--show-deltas')
                  ? (e) => print(jsonEncode(e))
                  : null,
              onEvent: (e) {
                if (e['type'] == 'toolStarted' &&
                    isCommandTool(e['name']) &&
                    e['isolation'] == 'none' &&
                    !warned) {
                  stderr.writeln(
                    e['name'] == 'run_command'
                        ? isolationWarning
                        : 'Warning: OS-level isolation is unavailable. Shell commands require confirmation.',
                  );
                  warned = true;
                }
                if (e['type'] == 'effectPreviewed') print(e['diff']);
                if (e['type'] == 'runStarted') {
                  print('Accepted request $request as turn ${e['runId']}');
                }
                print(jsonEncode(e));
                if (([
                          'modelOutputDelta',
                          'inputReceived',
                          'questionAsked',
                          'runPaused',
                          'compactionStarted',
                          'budgetReserved',
                        ].contains(e['type']) ||
                        isEffect(e) ||
                        e['type'] == 'jobSpawned' ||
                        e['type'] == 'policyEvaluated' &&
                            e['phase'] == 'execution') &&
                    e['type'] == crash)
                  exit(99);
              },
              afterEffect: (_) {
                if (crash == 'effectApplied') exit(99);
              },
            );
            if (result.duplicate)
              print(
                'Request $request already accepted as turn ${result.turnId}: ${result.status} ${result.answer ?? ''}',
              );
            exitCode = result.code;
            if (result.code != 0 || client == null) break;
            final next = session.queuedInput;
            if (next == null) break;
            resume = false;
            request = next.requestId;
            task = next.text;
          }
        } finally {
          await signal?.cancel();
          await term?.cancel();
          await input?.cancel();
          await session.close();
        }
      default:
        throw FormatException('Unknown command $action');
    }
  } catch (e) {
    stderr.writeln(e);
    exitCode = e is UnknownEffect
        ? 5
        : e is SessionBusy
        ? 6
        : 1;
  }
}
