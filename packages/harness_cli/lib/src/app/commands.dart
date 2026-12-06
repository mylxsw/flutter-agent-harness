part of 'controller.dart';

extension AgentCommands on AgentController {
  RuleStore get rules => RuleStore(
    Directory(p.join(store.directory.path, 'policy')),
    workspace.path,
  );
  Future<void> slash(String message) async {
    final words = parseSlash(message);
    final cmd = words.first.toLowerCase(), arg = words.skip(1).firstOrNull;
    switch (cmd) {
      case '/exit' || '/quit':
        exiting = true;
      case '/help':
        line(commands);
      case '/new':
        session = null;
        line('New session on the next message.');
      case '/resume':
        if (arg == null) {
          await slash('/sessions');
          return;
        }
        open(arg);
        line('Resumed session ${p.basename(session!.directory.path)}.');
      case '/sessions':
        if (sessions.isEmpty) line('No sessions yet.');
        for (final d in sessions) {
          final t = Transcript.fold(Session.history(d));
          final id = p.basename(d.path),
              activity = File(
                p.join(d.path, 'events.jsonl'),
              ).lastModifiedSync().toLocal();
          final text = (t.starts.values.firstOrNull?['message'] ?? '')
              .toString()
              .replaceAll('\n', ' ');
          final status = t.pause != null
              ? 'paused: ${t.pause!['reason']}'
              : t.unfinished.isNotEmpty
              ? 'interrupted'
              : 'idle';
          line(
            "${session?.directory.path == d.path ? '*' : ' '} ${id.substring(0, 8)} $id $activity ${t.starts.length} turns $status ${text.substring(0, text.length.clamp(0, 60))}",
          );
        }
      case '/model' || '/provider':
        if (arg == null) {
          for (final name
              in cmd == '/model' ? config.profiles.keys : providers.keys) {
            final d = cmd == '/model'
                ? config.displayProfile(config.profiles[name])
                : config.displayProfile({'provider': name});
            line(
              "${(cmd == '/model' ? profile['profile'] : profile['provider']) == name ? '*' : ' '} $name  ${d['provider']}/${d['model']}  ${d['apiKeyEnv']} ${d['apiKeySet'] ? 'set' : 'not set'}",
            );
          }
          line('Active model: $modelName');
          return;
        }
        if (cmd == '/model') {
          select(arg);
        } else {
          final named = config.profiles.entries
              .where((e) => e.value['provider'] == arg)
              .firstOrNull;
          select(named?.key ?? "$arg/${defaults(arg, env)['model']}");
        }
        line(
          'Active model: ${profile['profile'] ?? modelName} ($modelName). Applies from the next message.',
        );
      case '/tier':
        if (arg != null) tier = parseTier(arg);
        line(
          "Tier: $tier (write: ${tier == 'safe' ? 'ask' : 'allow'}, exec: ${tier == 'yolo' ? 'allow' : 'ask'})${arg == null ? '' : '. Applies from the next message.'}",
        );
      case '/config':
        line(config.show(active: {...description, 'tier': tier}));
      case '/status':
        final (a, b) = usage();
        final compaction =
            rows
                .where((e) => e['type'] == 'compactionCommitted')
                .lastOrNull?['compactionId'] ??
            'none';
        final endpoint = description['endpointOrigin'] ?? 'offline';
        final prices = profile['prices'];
        final cost = prices == null
            ? 'n/a (no prices in profile)'
            : '${prices['currency']} ${((a * prices['inputPerMillion'] + b * prices['outputPerMillion']) / 1000000).toStringAsFixed(4)} (estimate)';
        line(
          "workspace: ${workspace.path}\nstore: ${store.directory.path}\nsession: ${session == null ? 'none yet' : p.basename(session!.directory.path)}\nprofile: ${profile['profile'] ?? 'ad hoc'}\nmodel: $modelName\nendpoint: $endpoint ${description['endpointKind'] ?? ''}\ncompaction: $compaction\ncost: $cost\nstreaming: ${profile['stream']}\ntier: $tier\nrules: ${rules.file.path} (${rules.list().length})\ngrants: ${sessionGrants(rows).length}\ntokens: ${a + b}\n$isolationWarning",
        );
      case '/rules':
        final grants = sessionGrants(rows), saved = rules.list();
        if (arg == null || arg == 'list') {
          if (saved.isEmpty && grants.isEmpty)
            line('No active rules or grants.');
          for (final rule in [...saved, ...grants]) line(jsonEncode(rule));
        } else if (arg == 'revoke' && words.length == 3) {
          final id = words.last;
          if (saved.any((r) => r['ruleId'] == id)) {
            rules.revoke(id, newId());
          } else if (grants.any((g) => g['grantId'] == id)) {
            await session!.revokeGrant(id, newId());
          } else {
            throw FormatException('Unknown rule or grant $id.');
          }
          line('Revoked $id.');
        } else {
          throw const FormatException('Usage: /rules [list | revoke ID]');
        }
      case '/compact':
        if (arg != null && arg != 'now')
          throw const FormatException('Usage: /compact [now]');
        if (session == null && arg == null) {
          line('No session yet.');
          return;
        }
        view.info(
          'Context',
          await ensure().inspectContext(
            profile['contextWindow'] ?? 128000,
            profile['maxOutputTokens'] ?? 8192,
            policy,
            compact: arg == 'now',
            summarizer: client,
          ),
        );
      case '/resolve':
        if (session == null || arg == null)
          throw const FormatException(
            'Open the session and use /resolve CALL [--terminate].',
          );
        view.info(
          'Reconciliation',
          await session!.reconcile(
            arg,
            newId(),
            terminate: words.last == '--terminate',
          ),
        );
    }
  }
}
