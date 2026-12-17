part of 'controller.dart';

String permissionModeSummary(String mode, Lang l) => switch (mode) {
  'default' => l('Ask before writes and commands', '写文件、执行命令前先确认'),
  'acceptEdits' => l(
    'Allow workspace edits, ask before commands',
    '允许编辑工作区，执行命令前先确认',
  ),
  'plan' => l('Read-only planning', '只读规划'),
  'bypassPermissions' => l('Skip permission prompts', '跳过权限确认'),
  _ => throw StateError('Unknown permission mode'),
};

extension AgentCommands on AgentController {
  /// Why a connection's list may be out of date, for listings.
  String connectionNote(Connection c) {
    final e = catalog.cache.entry(c);
    if (!c.discovery) return '  (added by hand)';
    if (!c.ready(env)) return '  (API key required)';
    return switch (e?['status']) {
      null => '',
      'ok' || 'empty' => '',
      'auth' => '  (key rejected)',
      'unsupported' || 'forbidden' => '  (no model list)',
      _ when e?['fetchedAt'] != null =>
        '  (offline, cached ${e!['fetchedAt']})',
      _ => '  (unreachable)',
    };
  }

  /// The model `/provider NAME` switches to: a favorite or the default on
  /// that connection, else the built-in default, else its newest listed
  /// model.
  String modelFor(String name) {
    final c = catalog.connection(name);
    if (c == null) throw FormatException('Unknown connection $name.');
    for (final s in [?config.defaultModel, ...config.favorites]) {
      final resolved = config.aliases[s] is Map
          ? config.aliases[s]['model']
          : s;
      if (resolved.startsWith('$name/')) return s;
    }
    if (c.builtin) return '$name/${providers[c.protocol]!.$3}';
    final first = catalog.models(c).firstOrNull;
    if (first != null) return first.spec;
    throw FormatException('No models known for $name. Use /model to add one.');
  }

  Future<void> replaceConnectionKey(String name, Setup setup) async {
    final c = catalog.connection(name);
    if (c == null) throw FormatException('Unknown connection $name.');
    if (await setup.replaceKey(c) && using == name) {
      select(profile['profile'] ?? modelName);
    }
  }

  RuleStore get rules =>
      RuleStore(Directory(p.join(config.store.path, 'policy')), workspace.path);
  void applyPermissionMode(String value) {
    permissionMode = parsePermissionMode(value);
    line(l('Permission mode: $permissionMode', '权限模式：$permissionMode'));
  }

  Future<void> permissions(SetupUi? ui, {String? mode}) async {
    if (mode != null) {
      applyPermissionMode(mode);
      return;
    }
    if (ui == null) {
      line(l('Permission mode: $permissionMode', '权限模式：$permissionMode'));
      return;
    }
    await ui.session(() async {
      final next = await ui.pick(
        l('Permission mode', '权限模式'),
        [
          for (final value in permissionModes)
            Choice(value, value, detail: permissionModeSummary(value, l)),
        ],
        initial: permissionMode,
        arrowKeys: true,
      );
      if (next != null) applyPermissionMode(next);
    });
  }

  void showSkills() {
    final gate = createPolicy(
      PolicyOptions(
        permissionMode: permissionMode,
        sandbox: sandbox,
        agent: member,
      ),
      Workspace(workspace),
      config.store,
      session?.directory ?? config.store,
      rows,
      (_) {},
    );
    final skills = this.capabilities.skillCatalog(gate);
    if (skills.isEmpty) {
      line(l('No available skills.', '没有可用的 Skills。'));
      return;
    }
    line(
      [
        l('Available skills', '可用的 Skills'),
        for (final skill in skills)
          "${skill['name'] ?? skill['id']}  [${skill['source']}]\n  ${skill['description'] ?? skill['status']}",
      ].join('\n'),
    );
  }

  Future<void> memoryCommand(String? action) async {
    if (action == 'show') {
      line(
        '${projectMemory.file.path}\n${_memoryText ?? l('No project memory loaded.', '没有已加载的项目记忆。')}',
      );
      return;
    }
    if (action == null) {
      final terminal = config.host.terminal;
      final target = projectMemory.forEditing();
      line(target.path);
      if (terminal is! IoTerminal || !terminal.inputIsTerminal) return;
      final editor = editorArguments(env, config.host.os);
      Future<int> launch() async {
        try {
          final process = await Process.start(
            editor.first,
            [...editor.skip(1), target.path],
            mode: ProcessStartMode.inheritStdio,
            workingDirectory: target.parent.path,
          );
          return await process.exitCode;
        } on ProcessException {
          throw const FormatException(
            'Could not open the editor. Check VISUAL or EDITOR.',
          );
        }
      }

      final code = await (runEditor?.call(launch) ?? launch());
      if (code != 0) {
        line(l('Editor exited with status $code.', '编辑器退出状态为 $code。'));
        return;
      }
    }
    loadProjectMemory();
    line(
      _memoryText == null
          ? l('No project memory loaded.', '没有已加载的项目记忆。')
          : l('Project memory refreshed.', '项目记忆已刷新。'),
    );
  }

  Future<void> checkCommand(String cmd) async {
    if (!commandAvailable(cmd)) {
      throw const FormatException(
        'This command is unavailable in an agent session.',
      );
    }
    if (!const {'/exit', '/quit', '/help', '/agents', '/new'}.contains(cmd)) {
      await requireMemberAuthority();
    }
  }

  Future<void> slash(String message) async {
    final interactive = config.host.terminal.inputIsTerminal;
    final words = parseSlash(message);
    final cmd = words.first, arg = words.skip(1).firstOrNull;
    await checkCommand(cmd);
    switch (cmd) {
      case '/agent':
        line(memberDetails);
      case '/return':
        await returnFromExpert();
      case '/resume-expert':
        if (expertOwner == null || interruptibleTurn != null) {
          throw const FormatException(
            'Open an idle conversation owned by an expert.',
          );
        }
        await turn('', resume: true);
      case '/agents':
        if (arg == null) {
          if (config.agents.isEmpty) line('No named agents configured.');
          for (final agent in config.agents.values) {
            line('${agent.name}  ${agent.model}');
          }
        } else {
          await switchMember(arg);
          line(memberStatus);
        }
      case '/archive':
        await archiveMember();
        line('Agent session archived.');
      case '/exit' || '/quit':
        exiting = true;
      case '/help':
        line(
          member == null
              ? commands
                    .split('\n')
                    .where(
                      (line) =>
                          !line.startsWith('/resume-expert ') ||
                          commandAvailable('/resume-expert'),
                    )
                    .join('\n')
              : slashUsage.entries
                    .where((entry) => commandAvailable(entry.key))
                    .map(
                      (entry) => '${entry.value}  ${slashHelp(entry.key, l)}',
                    )
                    .join('\n'),
        );
      case '/new':
        await closeSession();
        try {
          loadProjectMemory();
        } on FormatException catch (e) {
          line(e.message);
        }
        line('New session on the next message.');
      case '/resume':
        if (arg == null) {
          await slash('/sessions');
          return;
        }
        await switchSession(findSession(arg));
        line('Resumed session ${p.basename(session!.directory.path)}.');
      case '/branch':
        line('Use /branch in the full-screen terminal UI to select a message.');
      case '/team':
        final rows = await listTeamWork();
        line(
          rows.isEmpty
              ? 'No shared work.'
              : const JsonEncoder.withIndent('  ').convert(rows),
        );
      case '/tasks':
        line(const JsonEncoder.withIndent('  ').convert(await listTasks()));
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
      case '/model':
        if (arg == null) {
          await catalog.fetchMissing(using: using);
          if (config.favorites.isNotEmpty) {
            line('Favorites:');
            for (final f in config.favorites) {
              line(
                "${(profile['profile'] ?? modelName) == f ? '*' : ' '} $f${f == config.defaultModel ? '  (default)' : ''}",
              );
            }
          }
          for (final c in catalog.visible(using: using)) {
            final models = catalog.models(c);
            line(
              '${c.name}  ${protocolNames[c.protocol]}  ${safeUrl(c.baseUrl)}  ${models.length} models${connectionNote(c)}',
            );
            for (final m in models.take(30)) {
              line(
                "${m.spec == modelName ? '*' : ' '}   ${m.spec}  ${windowLabel(m.info.contextWindow)}  ${priceLabel(m.info)}${m.source == 'manual' ? '  manual' : ''}",
              );
            }
            if (models.length > 30)
              line('    … ${models.length - 30} more; /model WORDS narrows');
          }
          line('Active model: $modelName');
          return;
        }
        if (!arg.contains('/')) await catalog.fetchMissing(using: using);
        select(arg);
        line(
          'Active model: ${profile['profile'] ?? modelName} ($modelName). Applies from the next message.',
        );
      case '/provider':
        if (arg == null) {
          for (final c in catalog.connections) {
            line(
              "${using == c.name ? '*' : ' '} ${c.name}  ${protocolNames[c.protocol]}  ${c.auth}",
            );
          }
          line('Active model: $modelName');
          return;
        }
        select(modelFor(arg));
        line(
          'Active model: ${profile['profile'] ?? modelName} ($modelName). Applies from the next message.',
        );
      case '/connect':
        final ui = setupUi?.call();
        if (ui == null)
          throw const FormatException('/connect needs a terminal.');
        final setup = Setup(config, catalog, ui);
        if (arg != null) {
          await ui.session(() => replaceConnectionKey(arg, setup));
          return;
        }
        final spec = await ui.session(() async {
          final added = await setup.addConnection();
          return added == null ? null : await setup.chooseModel(added.name);
        });
        if (spec == null) return;
        setup.remember(spec);
        select(spec);
        line('Active model: $modelName. Applies from the next message.');
      case '/permissions':
        await permissions(interactive ? setupUi?.call() : null, mode: arg);
      case '/sandbox':
        toggleSandbox();
      case '/mcp':
        if (member != null) {
          if (arg != null)
            throw const FormatException(
              'Use the agent turn to discover or invoke MCP tools.',
            );
          final sources = member!.definition.mcp;
          line('MCP: ${sources.isEmpty ? 'none' : sources.join(', ')}');
          return;
        }
        await mcpCommand(
          config,
          workspace.path,
          words.skip(1).toList(),
          line,
          capabilities: this.capabilities,
        );
      case '/skills':
        showSkills();
      case '/memory':
        await memoryCommand(arg);
      case '/config':
        line(
          config.show(
            active: {...description, 'permissionMode': permissionMode},
          ),
        );
      case '/usage':
        await showSessionUsage();
      case '/status':
        final owner = ownerStatus;
        if (owner.expert) line(memberStatus);
        final settings = owner.settings ?? const <String, dynamic>{};
        final selected = _describeModel(settings, owner.expert ? null : client);
        final compaction =
            rows
                .where((e) => e['type'] == 'compactionCommitted')
                .lastOrNull?['compactionId'] ??
            'none';
        final endpoint = selected['endpointOrigin'] ?? 'offline';
        final rate = (
          model: usageModel(settings),
          prices: settings['prices'] as Json?,
        );
        final totals = reportedUsage();
        final tokens = totals.tokens == null
            ? 'n/a'
            : '${totals.tokens}${totals.complete ? '' : ' (reported; incomplete)'}';
        final estimate = totals.estimatedCost(rate);
        final cost = rate.prices == null
            ? 'n/a (no prices in profile)'
            : estimate == null
            ? 'n/a (mixed models or missing usage)'
            : '$estimate (estimate)';
        line(
          "workspace: ${workspace.path}\nstore: ${store.directory.path}\nsession: ${session == null ? 'none yet' : p.basename(session!.directory.path)}\nprofile: ${settings['profile'] ?? 'ad hoc'}\nmodel: ${owner.model}\nconnection: ${owner.connection ?? 'none'} (${protocolNames[settings['provider']] ?? settings['provider']})\nendpoint: $endpoint ${selected['endpointKind'] ?? ''}\ncompaction: $compaction\ncost: $cost\nstreaming: ${settings['stream']}\npermission mode: ${owner.mode}\nrules: ${rules.file.path} (${rules.list().length})\ngrants: ${sessionGrants(rows).length}\ntokens: $tokens\n$sandboxStatus",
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
        if (arg != null && !const {'inspect', 'now'}.contains(arg))
          throw const FormatException('Usage: /compact [inspect | now]');
        if (session == null) {
          line('No session yet.');
          return;
        }
        final s = ensure(), firstEvent = rows.length;
        try {
          view.info(
            'Context',
            await s.inspectContext(
              profile['contextWindow'] ?? 128000,
              profile['maxOutputTokens'] ?? 8192,
              policy,
              compact: arg != 'inspect',
              compactionRatio: profile['contextCompactionRatio'] as num?,
              summarizer: client,
            ),
          );
        } finally {
          if (arg != 'inspect') {
            showUsageFooter(
              s.transcript.events
                  .skip(firstEvent)
                  .where((e) => e['standalone'] == true),
            );
          }
        }
      case '/resolve-expert':
        if (arg == null) {
          await showExpertEffects();
          return;
        }
        final primary = session;
        if (primary == null || interruptibleTurn != null) {
          throw const FormatException(
            'Open an idle conversation owned by an expert.',
          );
        }
        await _handoff(primary).acknowledgeEffect(
          words[1],
          words[2],
          (workspace, _, _, _, _) => workspace == this.workspace.path,
        );
        line('Verified outcome recorded.');
      case '/resolve':
        if (arg == null)
          throw const FormatException('Use /resolve CALL [--terminate].');
        if (session == null)
          throw const FormatException('Open the session first.');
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
