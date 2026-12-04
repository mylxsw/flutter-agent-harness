import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/durable.dart';
import 'package:flutter_agent_harness/openai.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:flutter_agent_harness/transcript.dart';
import 'scripted_agent.dart';

Future<void> main(List<String> args) async {
  try {
    if (args.isEmpty)
      throw FormatException(
        'Choose new, list, show, events, send, cancel or resolve',
      );
    final options = <String, String>{};
    for (var i = 1; i < args.length; i++) {
      final key = args[i];
      if (['--follow', '--stop-after-run'].contains(key)) {
        options[key] = 'true';
        continue;
      }
      if (![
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
                  (SessionWriter.active(d) ? 'active' : 'interrupted');
        print(
          jsonEncode({
            'sessionId': s.events.first['sessionId'],
            'workspace': s.workspace,
            'turns': s.starts.length,
            'status': status,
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
    final request = options['--request-id'] ?? newId();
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
          for (final run in state.unfinished)
            print('Interrupted turn ${run['runId']}');
          for (final call in state.calls.values.where(
            (e) => e['type'] == 'approvalRequested',
          ))
            print('Interrupted approval: ${call['arguments']['path']}');
        }
        for (final call in state.unresolved) {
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
        print(jsonEncode(await session.reconcile(need('--call'), request)));
      case 'cancel':
        final turn = session.cancel(request);
        print(
          turn == null ? 'No active turn' : 'Cancel requested for turn $turn',
        );
      case 'send':
        final task = need('--message');
        final decision = options['--decision'] ?? 'prompt';
        if (!['prompt', 'approve', 'deny'].contains(decision))
          throw FormatException('Invalid decision');
        final Model model = switch (options['--model'] ?? 'scripted') {
          'scripted' => scriptedAgent,
          'live' when options['--provider'] == 'openai' =>
            OpenAiModel.environment().call,
          _ => throw FormatException(
            'Choose scripted or live with --provider openai',
          ),
        };
        final token = Cancellation();
        final signal = Platform.isWindows
            ? null
            : ProcessSignal.sigint.watch().listen((_) => token.cancel());
        StreamIterator<String>? input;
        final crash = Platform.environment['HARNESS_TEST_EXIT_AFTER'];
        try {
          final result = await session.submit(
            request,
            task,
            model,
            (event) async {
              print(event['diff']);
              if (decision != 'prompt') return decision == 'approve';
              print('Approve this change? [y/N/cancel]');
              input ??= StreamIterator(
                stdin.transform(utf8.decoder).transform(const LineSplitter()),
              );
              if (!await input!.moveNext()) return false;
              final line = input!.current.trim().toLowerCase();
              if (line == 'cancel') token.cancel();
              return ['y', 'yes', 'approve'].contains(line);
            },
            cancel: token,
            onEvent: (e) {
              if (e['type'] == 'runStarted') {
                print('Accepted request $request as turn ${e['runId']}');
              }
              print(jsonEncode(e));
              if (isWrite(e) && e['type'] == crash) exit(99);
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
        } finally {
          await signal?.cancel();
          await input?.cancel();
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
