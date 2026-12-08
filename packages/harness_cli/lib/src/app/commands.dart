part of 'controller.dart';

String tierSummary(String tier, Lang l, {bool? sandboxVerified}) =>
    switch (tier) {
      'safe' => l('Ask before writes and commands', '写文件、执行命令前先问你'),
      'semi_auto' when sandboxVerified == true => l(
        'Allow writes and offline shell, confirm direct commands',
        '写入和离线 Shell 免确认，直接执行需确认',
      ),
      'semi_auto' when sandboxVerified == false => l(
        'Ask before writes and commands while the sandbox is unavailable',
        '沙箱不可用时，写文件和执行命令均需确认',
      ),
      'semi_auto' => l('Allow writes, confirm commands', '写文件免确认，运行命令需确认'),
      _ => l(
        'Allow writes and direct commands. Shell elevation requires approval.',
        '写入和直接执行免确认。Shell 权限提升需确认。',
      ),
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

  RuleStore get rules => RuleStore(
    Directory(p.join(store.directory.path, 'policy')),
    workspace.path,
  );
  List<Json> get activePermissions => [...rules.list(), ...sessionGrants(rows)];

  List<Choice> get permissionTiers => [
    for (final value in ['safe', 'semi_auto', 'yolo'])
      Choice(
        value,
        value,
        detail: tierSummary(value, l, sandboxVerified: sandbox.verified),
      ),
  ];

  void applyPermissionTier(String value) {
    final next = parseTier(value);
    if (next == tier) return;
    tier = next;
    line(
      l(
        'Permission tier: $tier — ${tierSummary(tier, l, sandboxVerified: sandbox.verified)}. Applies from the next message.',
        '权限档：$tier，${tierSummary(tier, l, sandboxVerified: sandbox.verified)}。从下一条消息起生效。',
      ),
    );
  }

  Future<void> permissions(
    SetupUi? ui, {
    String? mode,
    Future<void> Function()? showRules,
  }) async {
    if (mode != null) {
      applyPermissionTier(mode);
      return;
    }
    if (ui == null) return;
    await ui.session(() async {
      final ask = l('Ask', '询问');
      final allow = l('Allow', '允许');
      final next = await ui.pick(
        l('Permission tier', '权限档'),
        [
          for (final choice in permissionTiers)
            Choice(
              '${tier == choice.value ? '● ' : '  '}${choice.value == 'yolo' ? 'YOLO' : choice.value}',
              choice.value,
              detail: [
                choice.value == 'yolo' ||
                        choice.value == 'semi_auto' && sandbox.verified
                    ? allow
                    : ask,
                choice.value == 'yolo' ? allow : ask,
                choice.value != 'safe' && sandbox.verified ? allow : ask,
              ].join('/'),
            ),
          if (activePermissions.isNotEmpty)
            Choice(l('Saved permissions', '已保存的授权'), 'rules', key: 'r'),
        ],
        initial: tier,
        subtitle: l(
          'Writes / direct commands / offline shell',
          '写文件 / 直接执行 / 离线 Shell',
        ),
        arrowKeys: true,
      );
      if (next == 'rules') {
        await (showRules?.call() ?? pickSavedPermission(ui));
      } else if (next != null) {
        applyPermissionTier(next);
      }
    });
  }

  List<Choice> savedPermissionChoices(List<Json> saved) => [
    for (final rule in saved)
      Choice(
        '${rule.containsKey('ruleId') ? 'workspace' : 'session'} ${rule['effect'] ?? 'allow'} ${rule['tool']}',
        '/rules revoke ${rule['ruleId'] ?? rule['grantId']}',
        detail:
            "${resourceLabel(rule['scope'] ?? {})}  ${(rule['ruleId'] ?? rule['grantId']).toString().split('-').first}",
      ),
  ];

  Future<bool> confirmPermission(SetupUi ui, String title) async =>
      await ui.pick(title, [
        Choice(l('Keep current setting', '保持不变'), 'no', key: 'n'),
        Choice(l('Confirm', '确认'), 'yes', key: 'y'),
      ], arrowKeys: config.host.terminal.inputIsTerminal) ==
      'yes';

  Future<void> revokePickedPermission(SetupUi ui, String action) async {
    if (await confirmPermission(ui, l('Revoke this permission?', '撤销这条授权？'))) {
      await slash(action);
    }
  }

  Future<void> pickSavedPermission(SetupUi ui) async {
    final selected = await ui.pick(
      l('Saved permissions', '已保存的授权'),
      [
        ...savedPermissionChoices(activePermissions),
        Choice(l('Close', '关闭'), 'close', key: 'q'),
      ],
      initial: 'close',
      arrowKeys: true,
    );
    if (selected != null && selected != 'close') {
      await revokePickedPermission(ui, selected);
    }
  }

  // Preserve the prompts that callers can answer via piped input.
  Future<void> pipedPermissions(SetupUi? ui) async {
    if (ui == null) {
      pipedTier(null);
      await slash('/rules list');
      line('Manage saved permissions with /rules revoke ID.');
      return;
    }
    await ui.session(() async {
      final saved = activePermissions;
      final selected = await ui.pick(
        l('Permissions', '权限'),
        [
          Choice(l('Close', '关闭'), 'close', key: 'q'),
          Choice(l('Change permission tier', '更改权限档'), 'tier'),
          Choice(l('Saved permissions', '已保存的授权'), '', heading: true),
          if (saved.isEmpty)
            Choice(
              l('No active rules or grants.', '没有有效的规则或授权。'),
              '',
              heading: true,
            ),
          ...savedPermissionChoices(saved),
        ],
        subtitle: l('Current tier: $tier', '当前权限档：$tier'),
        initial: 'close',
      );
      if (selected == null || selected == 'close') return;
      if (selected == 'tier') {
        final next = await ui.pick(
          l('Permission tier', '权限档'),
          permissionTiers,
          initial: tier,
        );
        if (next == null || next == tier) return;
        if (await confirmPermission(
          ui,
          l('Change permission tier to $next?', '将权限档改为 $next？'),
        )) {
          pipedTier(next);
        }
      } else {
        await revokePickedPermission(ui, selected);
      }
    });
  }

  void pipedTier(String? mode) {
    if (mode != null) tier = parseTier(mode);
    line(
      "Tier: $tier (write: ${tier == 'yolo' || tier == 'semi_auto' && sandbox.verified ? 'allow' : 'ask'}, exec: ${tier == 'yolo' ? 'allow' : 'ask'})${mode == null ? '' : '. Applies from the next message.'}",
    );
  }

  void showSkills() {
    final gate = createPolicy(
      PolicyOptions(tier: tier, sandbox: sandbox),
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

  Future<void> slash(String message) async {
    final interactive = config.host.terminal.inputIsTerminal;
    final words = parseSlash(message, piped: !interactive);
    final cmd = words.first, arg = words.skip(1).firstOrNull;
    switch (cmd) {
      case '/exit' || '/quit':
        exiting = true;
      case '/help':
        line(commands);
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
        if (arg != null && !interactive) {
          throw const FormatException('Usage: /permissions');
        }
        final ui = setupUi?.call();
        if (interactive && (ui != null || arg != null)) {
          await permissions(ui, mode: arg);
        } else {
          await pipedPermissions(ui);
        }
      case '/mcp':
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
      case '/tier':
        pipedTier(arg);
      case '/config':
        line(config.show(active: {...description, 'tier': tier}));
      case '/usage':
        await showSessionUsage();
      case '/status':
        final compaction =
            rows
                .where((e) => e['type'] == 'compactionCommitted')
                .lastOrNull?['compactionId'] ??
            'none';
        final endpoint = description['endpointOrigin'] ?? 'offline';
        final rate = usageRate;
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
          "workspace: ${workspace.path}\nstore: ${store.directory.path}\nsession: ${session == null ? 'none yet' : p.basename(session!.directory.path)}\nprofile: ${profile['profile'] ?? 'ad hoc'}\nmodel: $modelName\nconnection: ${using ?? 'none'} (${protocolNames[profile['provider']] ?? profile['provider']})\nendpoint: $endpoint ${description['endpointKind'] ?? ''}\ncompaction: $compaction\ncost: $cost\nstreaming: ${profile['stream']}\ntier: $tier\nrules: ${rules.file.path} (${rules.list().length})\ngrants: ${sessionGrants(rows).length}\ntokens: $tokens\n$sandboxStatus",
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
        final s = ensure(), firstEvent = rows.length;
        try {
          view.info(
            'Context',
            await s.inspectContext(
              profile['contextWindow'] ?? 128000,
              profile['maxOutputTokens'] ?? 8192,
              policy,
              compact: arg == 'now',
              summarizer: client,
            ),
          );
        } finally {
          if (arg == 'now') {
            showUsageFooter(
              s.transcript.events
                  .skip(firstEvent)
                  .where((e) => e['standalone'] == true),
            );
          }
        }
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
