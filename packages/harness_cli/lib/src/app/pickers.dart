import 'dart:convert';
import 'package:flutter_agent_harness/policy_host.dart';
import 'package:flutter_agent_harness/questions.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:flutter_agent_harness/transcript.dart';
import 'package:path/path.dart' as path;
import 'conversation.dart';
import 'providers.dart';
import 'controller.dart';
import 'slash.dart';

String pauseLabel(String reason) => switch (reason) {
  'awaitingAnswer' => 'waiting for your answer',
  'tokenBudget' => 'token budget reached',
  'costBudget' => 'cost budget reached',
  'providerUnavailable' => 'provider unavailable',
  'contextOverflow' => 'context window is full',
  _ => reason,
};

extension ConversationActions on ConversationScreen {
  Future<void> command(String message) async {
    if (agent.active != null) {
      final words = parseSlash(message);
      if (![
            '/model',
            '/provider',
            '/tier',
            '/status',
            '/config',
            '/help',
            '/rules',
            '/sessions',
            '/compact',
          ].contains(words.first) ||
          words.first == '/rules' && words.contains('revoke') ||
          words.first == '/compact' && words.length > 1) {
        notice('Wait for the turn to finish, or press Ctrl+C to cancel it.');
        return;
      }
    }
    if (message != '?') {
      final words = parseSlash(message);
      if (words.length == 1 || words.first == '/rules' && words.length == 2) {
        message = words.join(' ');
      }
    }
    final options = <Option>[];
    String title;
    switch (message) {
      case '/tier':
        title = 'Permission tier';
        for (final t in ['safe', 'semi_auto', 'yolo']) {
          final summary = switch (t) {
            'safe' => 'Ask before writes and commands',
            'semi_auto' => 'Allow writes, ask before commands',
            _ => 'Allow writes and commands',
          };
          options.add(
            Option(
              "${agent.tier == t ? '● ' : ''}${t.toUpperCase().replaceAll('_', '-')}  $summary",
              '/tier $t',
            ),
          );
        }
      case '/model' || '/provider':
        title = message == '/model' ? 'Select model' : 'Select provider';
        final profiles = agent.config.profiles;
        for (final name
            in message == '/model' ? profiles.keys : providers.keys) {
          final meta = agent.config.displayProfile(
            message == '/model' ? profiles[name] : {'provider': name},
          );
          final enabled = meta['apiKeySet'] == true;
          options.add(
            Option(
              "${(message == '/model' ? agent.profile['profile'] : agent.profile['provider']) == name ? '● ' : ''}$name · ${meta['provider']}/${meta['model']} · ${enabled ? 'set' : 'not set'}",
              '$message $name',
              enabled: enabled,
            ),
          );
        }
        if (message == '/model')
          options.add(Option('Scripted · offline', '/model scripted'));
      case '/sessions':
        title = 'Workspace sessions';
        for (final d in agent.sessions) {
          final id = path.basename(d.path);
          final state = Transcript.fold(Session.history(d));
          final starts = state.starts.values;
          final status = state.pause != null
              ? 'paused'
              : state.unfinished.isNotEmpty
              ? 'interrupted'
              : 'idle';
          options.add(
            Option(
              "${id.substring(0, 8)} · $status · ${starts.length} turns · ${starts.firstOrNull?['message'] ?? ''}",
              '/resume $id',
            ),
          );
        }
      case '/rules' || '/rules list':
        title = 'Permission rules';
        for (final r in [...agent.rules.list(), ...sessionGrants(agent.rows)]) {
          final workspace = r.containsKey('ruleId');
          options.add(
            Option(
              "${workspace ? 'workspace' : 'session'} · ${r['tool']} · ${resourceLabel(r['scope'] ?? {})} · ${(r['ruleId'] ?? r['grantId']).toString().substring(0, 8)}",
              "/rules revoke ${r['ruleId'] ?? r['grantId']}",
            ),
          );
        }
      case '/help' || '?':
        await choose(
          Picker(
            'Commands and keys',
            [Option('Close', 'close')],
            kind: PickerKind.help,
            detail:
                '$commands\nCtrl+C cancel · Page Up/Down scroll · Shift+Enter newline',
          ),
        );
        return;
      case '/config':
        final data = jsonDecode(
          agent.config.show(active: {...agent.description, 'tier': agent.tier}),
        );
        info('Configuration', data);
        return;
      default:
        await agent.slash(message);
        if (message == '/new' || message.startsWith('/resume ')) replay();
        return;
    }
    final selected = await choose(
      Picker(
        title,
        options,
        kind: message.startsWith('/rules') ? PickerKind.rules : PickerKind.list,
        filterable: ['/model', '/provider', '/sessions'].contains(message),
        detail: options.isEmpty ? 'No entries yet.' : '',
      ),
    );
    if (selected == null) return;
    if (agent.active != null &&
        (selected.startsWith('/resume ') ||
            selected.startsWith('/rules revoke '))) {
      notice('This action is available when the agent is idle.');
      return;
    }
    if (selected == '/tier yolo' || selected.startsWith('/rules revoke ')) {
      final ok = await choose(
        Picker(
          selected == '/tier yolo'
              ? 'Allow commands without approval?'
              : 'Revoke this permission?',
          [
            Option('Keep current setting', 'no', key: 'n'),
            Option('Confirm', 'yes', key: 'y'),
          ],
          kind: PickerKind.confirm,
        ),
      );
      if (ok != 'yes') return;
    }
    await agent.slash(selected);
    if (selected.startsWith('/resume ')) replay();
  }

  Future<void> handlePause() async {
    final session = agent.session;
    final pause = session?.transcript.pause;
    if (session == null || pause == null) return;
    final reason = pause['reason'];
    if (reason == 'awaitingAnswer') {
      final q = questions(
        agent.rows,
      ).where((e) => e['status'] == 'pending').firstOrNull;
      if (q == null) return;
      final a = await ask(q);
      if (a == null) return;
      await session.answer(
        q['questionId'],
        newId(),
        text: a['text'],
        choice: a['choice'],
        decline: a['decline'] ?? false,
      );
    } else {
      final token = reason == 'tokenBudget', cost = reason == 'costBudget';
      final action = await choose(
        Picker(
          'Turn paused: ${token
              ? 'token budget reached'
              : cost
              ? 'cost budget reached'
              : reason}',
          [
            Option(
              token
                  ? 'Add tokens'
                  : cost
                  ? 'Add budget'
                  : 'Retry',
              'resume',
              key: token
                  ? 't'
                  : cost
                  ? 'c'
                  : 'r',
            ),
            Option('Stop this turn', 'stop', key: 'x'),
          ],
          detail:
              'Tokens used: ${agent.usage(pause['runId']).$1 + agent.usage(pause['runId']).$2}',
        ),
      );
      if (action == null) return;
      if (action == 'stop') {
        await session.cancelPaused(newId());
        notice('Turn cancelled.');
        return;
      }
      if (token || cost) {
        final declared = agent.rows
            .where(
              (r) =>
                  r['type'] == 'constraintsDeclared' &&
                  r['runId'] == pause['runId'],
            )
            .lastOrNull;
        final fallback = token
            ? (declared?['tokenBudget'] ?? 10000)
            : ((declared?['costMicros'] ?? 1000000) / 1000000);
        var prompt = 'Amount (Enter for $fallback)';
        while (true) {
          final value = await choose(Picker(prompt, [], textInput: true));
          if (value == null) return;
          final n = value.isEmpty
              ? fallback
              : token
              ? int.tryParse(value)
              : num.tryParse(value);
          if (n is num && n.isFinite && n > 0) {
            await agent.turn(
              '',
              resume: true,
              addTokens: token ? n.toInt() : null,
              addCost: cost ? agent.micros(n) : null,
            );
            return;
          }
          prompt = 'Enter a positive ${token ? 'integer' : 'amount'}';
        }
      }
    }
    await agent.turn('', resume: true);
  }
}
