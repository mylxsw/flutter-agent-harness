import 'dart:async';
import 'dart:convert';
import 'package:flutter_agent_harness/policy_host.dart';
import 'package:flutter_agent_harness/questions.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'conversation.dart';
import 'l10n.dart';
import 'catalog.dart';
import 'config.dart';
import 'init.dart';
import 'controller.dart';
import 'sessions.dart';
import 'slash.dart';
import 'text_width.dart';
import 'workspace_info.dart';

String pauseLabel(String reason, [Lang l = Lang.en]) => switch (reason) {
  'awaitingAnswer' => l('waiting for your answer', '等你回答'),
  'awaitingApproval' => l('waiting for your approval', '停在审批'),
  'tokenBudget' => l('token budget reached', '已达到 token 预算'),
  'costBudget' => l('cost budget reached', '已达到费用预算'),
  'providerUnavailable' => l('provider unavailable', '模型服务不可用'),
  'contextOverflow' => l('context window is full', '上下文已满'),
  'deadline' => l('time limit reached', '已到时间上限'),
  _ => reason,
};

String tierSummary(String tier, Lang l) => switch (tier) {
  'safe' => l('Ask before writes and commands', '写文件、执行命令前先问你'),
  'semi_auto' => l('Allow writes, ask before commands', '写文件不再询问，执行命令前先问你'),
  _ => l('Allow writes and commands', '写文件和执行命令都不再询问'),
};

String tierName(String tier) => tier == 'semi_auto' ? 'semi' : tier;

/// Keys shown by `?` and `/help`.
String keyHelp(Lang l) {
  final rows = [
    ('Enter', l('Send', '发送')),
    ('Shift+Enter', l('New line (or end the line with \\)', '换行（或行尾输入 \\）')),
    (
      'Esc',
      l('Interrupt the turn; completed work is kept', '中断当前回合（保留已完成的工作）'),
    ),
    ('/', l('Command palette', '命令面板')),
    ('@', l('Reference a file', '引用文件')),
    (
      '!',
      l(
        'Run a shell command; output goes with your next message',
        '直接运行 shell 命令，结果随下一条消息进入上下文',
      ),
    ),
    (
      'Shift+Tab',
      l('Cycle permission tier safe → semi → yolo', '切换权限档 safe → semi → yolo'),
    ),
    (
      'Ctrl+O',
      l('Expand or collapse tool output and diffs', '展开 / 收起工具输出和 diff'),
    ),
    ('↑ / Ctrl+R', l('Previous input / search history', '历史输入 / 搜索历史')),
    ('PgUp / PgDn / End', l('Scroll the conversation', '滚动对话')),
    ('Ctrl+C ×2', l('Exit (the session is saved)', '退出（会话自动保存）')),
  ];
  final width = rows.map((r) => cells(r.$1)).reduce((a, b) => a > b ? a : b);
  final usage = slashUsage.values.map(cells).reduce((a, b) => a > b ? a : b);
  return [
    for (final (k, v) in rows) '${padCells(k, width)}  $v',
    '',
    for (final c in slashUsage.keys.where((c) => c != '/quit'))
      '${padCells(slashUsage[c]!, usage + 2)}${slashHelp(c, l)}',
  ].join('\n');
}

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
        notice(
          l(
            'Wait for the turn to finish, or press Esc to interrupt it.',
            '等这一轮结束，或按 Esc 中断后再用这个命令。',
          ),
        );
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
    String title, subtitle = '', hint = '';
    var header = <String>[];
    List<(String, String, String)> Function(Option)? preview;
    switch (message) {
      case '/tier':
        title = l('Permission tier', '权限档');
        for (final t in ['safe', 'semi_auto', 'yolo']) {
          options.add(
            Option(
              "${agent.tier == t ? '● ' : '  '}${tierName(t)}",
              '/tier $t',
              cells: [
                "${agent.tier == t ? '● ' : '  '}${tierName(t)}",
                tierSummary(t, l),
              ],
            ),
          );
        }
      case '/model':
        await modelPicker();
        return;
      case '/connect':
        await connect();
        return;
      case '/provider':
        title = l('Switch connection', '切换连接');
        hint = l('Enter switch · Esc cancel', 'Enter 切换 · Esc 取消');
        for (final c in agent.catalog.connections) {
          final enabled = c.ready(agent.env);
          options.add(
            Option(
              c.name,
              '/provider ${c.name}',
              enabled: enabled,
              cells: [
                "${agent.using == c.name ? '● ' : '  '}${c.name}",
                '${protocolNames[c.protocol]}',
                c.keyless
                    ? l('no key needed', '无需密钥')
                    : "${c.apiKeyEnv} ${enabled ? '✓' : l('not set', '未设置')}",
              ],
            ),
          );
        }
      case '/sessions' || '/resume':
        final summaries = <SessionSummary>[];
        for (final d in agent.sessions) {
          try {
            summaries.add(SessionSummary.read(d, l));
          } on Object {
            continue;
          }
        }
        title = l('Resume session', '恢复会话');
        subtitle =
            '${fitTail(homePath(agent.workspace.path, agent.env), 48)} · ${l('${summaries.length} sessions', '${summaries.length} 个')}';
        hint = agent.active == null
            ? l('Enter resume · Esc cancel', 'Enter 恢复 · Esc 取消')
            : l('Available when the turn ends', '本轮结束后才能切换');
        for (final s in summaries) {
          final current = agent.session?.directory.path == s.directory.path;
          final meta = s.paused == 'awaitingApproval'
              ? '◆ ${pauseLabel(s.paused!, l)} ${s.interruptedTool ?? ''}'
                    .trimRight()
              : s.paused != null
              ? '◆ ${l('paused', '暂停')}: ${pauseLabel(s.paused!, l)}'
              : s.interrupted
              ? '◆ ${l('interrupted', '中断于')} ${s.interruptedTool ?? l('a turn', '一轮对话')}'
              : [
                  l(
                    '${s.turns} turn${s.turns == 1 ? '' : 's'}',
                    '${s.turns} 轮',
                  ),
                  l(
                    '${s.files} file${s.files == 1 ? '' : 's'}',
                    '${s.files} 文件',
                  ),
                  if (s.model != null) s.model!,
                ].join(' · ');
          options.add(
            Option(
              s.title,
              '/resume ${s.id}',
              cells: [
                ago(s.updated, l),
                fitCells('${current ? '● ' : ''}${clean(s.title)}', 36),
                meta,
              ],
              data: s,
            ),
          );
        }
        preview = (o) {
          final steps = (o.data as SessionSummary).steps;
          final tool = steps
              .where((s) => s.$1 == '✓' || s.$1 == '✗')
              .map((s) => cells(s.$2.split('  ').first))
              .fold(0, (a, b) => a > b ? a : b);
          return [
            for (final (mark, text, summary) in steps)
              (
                mark,
                mark == '✓' || mark == '✗'
                    ? '${padCells(text.split('  ').first, tool)}  ${clean(text.split('  ').skip(1).join('  '))}'
                    : clean(text)
                          .replaceAll(
                            RegExp(r'\*\*|`|^#+ ', multiLine: true),
                            '',
                          )
                          .replaceAll(RegExp(r'\s+'), ' '),
                clean(summary),
              ),
          ];
        };
      case '/rules' || '/rules list':
        title = l('Saved permissions', '已保存的授权');
        hint = l('↑↓ select · r revoke · Esc close', '↑↓ 选择 · r 撤销 · Esc 关闭');
        for (final r in [...agent.rules.list(), ...sessionGrants(agent.rows)]) {
          final workspace = r.containsKey('ruleId');
          final id = (r['ruleId'] ?? r['grantId']).toString();
          options.add(
            Option(
              "${workspace ? 'workspace' : 'session'} ${r['tool']} ${resourceLabel(r['scope'] ?? {})}",
              '/rules revoke $id',
              cells: [
                workspace ? 'workspace' : 'session',
                '${r['tool']}',
                resourceLabel(r['scope'] ?? {}),
                id.substring(0, 8),
              ],
            ),
          );
        }
      case '/help' || '?':
        await choose(
          Picker(
            l('Commands and keys', '命令与快捷键'),
            [Option(l('Close', '关闭'), 'close')],
            kind: PickerKind.help,
            detail: keyHelp(l),
            hint: l('↑↓ scroll · Esc close', '↑↓ 滚动 · Esc 关闭'),
          ),
        );
        return;
      case '/config':
        final data = jsonDecode(
          agent.config.show(active: {...agent.description, 'tier': agent.tier}),
        );
        info(l('Configuration', '配置'), data);
        return;
      default:
        try {
          await agent.slash(message);
        } on AmbiguousModel {
          // Several models match: let the user pick among them.
          await modelPicker(filter: parseSlash(message)[1]);
          return;
        }
        if (message == '/new' || message.startsWith('/resume ')) replay();
        return;
    }
    final selected = await choose(
      Picker(
        title,
        options,
        kind: message.startsWith('/rules') ? PickerKind.rules : PickerKind.list,
        filterable: [
          '/model',
          '/provider',
          '/sessions',
          '/resume',
        ].contains(message),
        detail: options.isEmpty ? l('No entries yet.', '还没有记录。') : '',
        subtitle: subtitle,
        hint: hint,
        header: header,
        preview: preview,
      ),
    );
    if (selected == null) return;
    if (agent.active != null &&
        (selected.startsWith('/resume ') ||
            selected.startsWith('/rules revoke '))) {
      notice(
        l('This action is available when the agent is idle.', '这一轮结束后才能这样做。'),
      );
      return;
    }
    if (selected == '/tier yolo' || selected.startsWith('/rules revoke ')) {
      if (!await confirm(selected == '/tier yolo')) return;
    }
    if (selected.startsWith('/tier ')) {
      agent.tier = selected.substring(6);
      notice(
        l(
          'Permission tier: ${tierName(agent.tier)} — ${tierSummary(agent.tier, l)}. Applies from the next message.',
          '权限档：${tierName(agent.tier)}，${tierSummary(agent.tier, l)}。从下一条消息起生效。',
        ),
      );
      return;
    }
    if (selected.startsWith('/provider ')) {
      agent.select(agent.modelFor(selected.substring(10)));
      switched();
      return;
    }
    await agent.slash(selected);
    if (selected.startsWith('/resume ')) replay();
  }

  Future<bool> confirm(bool yolo) async =>
      await choose(
        Picker(
          yolo
              ? l('Allow writes and commands without asking?', '写文件和执行命令都不再询问？')
              : l('Revoke this permission?', '撤销这条授权？'),
          [
            Option(l('Keep current setting', '保持不变'), 'no', key: 'n'),
            Option(l('Confirm', '确认'), 'yes', key: 'y'),
          ],
          kind: PickerKind.confirm,
          hint: l('y confirm · n or Esc cancel', 'y 确认 · n 或 Esc 取消'),
        ),
      ) ==
      'yes';

  void switched() => notice(
    l(
      'Model: ${agent.demo ? 'scripted (demo)' : agent.modelName}. Applies from the next message.',
      '模型：${agent.demo ? 'scripted（演示）' : agent.modelName}，从下一条消息起生效。',
    ),
  );

  /// Status shown beside a connection's group title.
  String groupNote(Connection c, int count) {
    final e = agent.catalog.cache.entry(c);
    if (!c.ready(agent.env))
      return l('${c.apiKeyEnv} not set', '未设置 ${c.apiKeyEnv}');
    if (!c.discovery) return l('added by hand · $count', '手动 · $count 个');
    final fetched = DateTime.tryParse(e?['fetchedAt'] ?? '');
    final age = fetched == null ? '' : ago(fetched.toLocal(), l);
    return switch (e?['status']) {
      'ok' || 'empty' => l('$count · $age', '$count 个 · $age'),
      'auth' => l('key rejected · /connect to fix', '密钥被拒绝'),
      'unsupported' ||
      'forbidden' => l('no model list · $count added', '没有模型列表 · 已添加 $count 个'),
      'offline' || 'unavailable' when fetched != null => l(
        'offline · cached $age · Ctrl+R retry',
        '离线 · 使用$age的缓存 · Ctrl+R 重试',
      ),
      'offline' ||
      'unavailable' => l('unreachable · Ctrl+R retry', '连不上 · Ctrl+R 重试'),
      _ => l('$count', '$count 个'),
    };
  }

  /// `/model`: favorites first, then every connection's models in one
  /// searchable list. Lists not fetched yet are fetched before it opens;
  /// stale ones refresh in the background for the next time.
  Future<void> modelPicker({String filter = '', String? initial}) async {
    final catalog = agent.catalog, using = agent.using;
    final missing = catalog
        .visible(using: using)
        .where(
          (c) =>
              c.discovery &&
              c.ready(agent.env) &&
              catalog.cache.entry(c) == null,
        )
        .toList();
    if (missing.isNotEmpty) {
      notice(
        l(
          'Fetching models from ${missing.map((c) => c.name).join(', ')}…',
          '正在从 ${missing.map((c) => c.name).join('、')} 获取模型列表…',
        ),
      );
      await catalog.fetchMissing(using: using);
    }
    unawaited(catalog.refreshStale(using: using).catchError((_) {}));
    final current = agent.profile['profile'] ?? agent.modelName;
    final favorites = agent.config.favorites;
    Option row(
      String spec,
      ModelInfo? info,
      String note, {
      bool searchOnly = false,
      String? label,
    }) {
      final mark = spec == current
          ? '● '
          : favorites.contains(spec)
          ? '★ '
          : '  ';
      return Option(
        spec,
        '/model $spec',
        data: spec,
        searchOnly: searchOnly,
        cells: [
          '$mark${label ?? spec}',
          windowLabel(info?.contextWindow),
          info == null ? '—' : priceLabel(info),
          [
            if (spec == agent.config.defaultModel) l('default', '默认'),
            note,
          ].where((s) => s.isNotEmpty).join(' · '),
        ],
      );
    }

    ModelInfo? infoOf(String spec) {
      final target = agent.config.aliases[spec] is Map
          ? agent.config.aliases[spec]['model'] as String
          : spec;
      final parts = catalog.split(target);
      return parts == null ? null : catalog.info(parts.$1, parts.$2);
    }

    final options = <Option>[];
    if (favorites.isNotEmpty) {
      options.add(
        Option(l('★ Favorites', '★ 常用'), '', heading: true, enabled: false),
      );
      for (final f in favorites) {
        final alias = agent.config.aliases[f];
        options.add(
          row(f, infoOf(f), alias is Map ? '→ ${alias['model']}' : ''),
        );
      }
    }
    for (final c in catalog.visible(using: using)) {
      final models = catalog.models(c);
      options.add(
        Option(
          '${c.name} · ${protocolNames[c.protocol]} · ${groupNote(c, models.length)}',
          '',
          heading: true,
          enabled: false,
        ),
      );
      final fold = models.length > 20;
      for (final m in models) {
        if (favorites.contains(m.spec)) continue;
        options.add(
          row(
            m.spec,
            m.info,
            m.source == 'manual' ? l('added by hand', '手动') : '',
            searchOnly: fold,
            label: '${c.name}/${m.info.id}',
          ),
        );
      }
      if (fold)
        options.add(
          Option(
            l(
              '  … ${models.length} models; type to search',
              '  … 共 ${models.length} 个，输入文字搜索',
            ),
            '',
            enabled: false,
          ),
        );
    }
    options
      ..add(
        Option(
          l('+ Add a connection…', '+ 添加连接…'),
          '/connect',
          divider: true,
          cells: [l('+ Add a connection…', '+ 添加连接…'), '', '', ''],
        ),
      )
      ..add(
        Option(
          'scripted',
          '/model scripted',
          cells: [
            '${agent.demo ? '● ' : '  '}scripted',
            '',
            '',
            l('demo · calls no API', '演示 · 不调用 API'),
          ],
        ),
      );
    Option? custom(String text) {
      final query = text.trim();
      if (!RegExp(r'^\S+$').hasMatch(query)) return null;
      final parts = catalog.split(query);
      final spec = parts != null
          ? query
          : using == null || agent.demo
          ? null
          : '$using/$query';
      if (spec == null) return null;
      return Option(
        spec,
        '/model $spec',
        data: spec,
        cells: [
          l('  Use custom ID', '  使用自定义 ID'),
          '',
          '',
          l('$spec (not in the list)', '$spec（不在列表里）'),
        ],
      );
    }

    final selected = await choose(
      Picker(
        l('Switch model', '切换模型'),
        options,
        filterable: true,
        fuzzy: true,
        custom: custom,
        initial: initial ?? current,
        initialFilter: filter,
        subtitle: l(
          'applies from the next message; this conversation is kept',
          '从下一条消息起生效，当前对话保留',
        ),
        hint: l(
          'Enter switch · Tab default · Ctrl+F ★ · Ctrl+R refresh · → edit · Esc',
          'Enter 切换 · Tab 设为默认 · Ctrl+F ★ · Ctrl+R 刷新 · → 详情 · Esc',
        ),
        header: [
          l('model', '模型'),
          l('context', '上下文'),
          l('price in/out', '价格 入/出'),
          '',
        ],
        actions: const {
          'ctrl+f': 'favorite',
          'ctrl+r': 'refresh',
          'right': 'edit',
        },
      ),
    );
    if (selected == null) return;
    final space = selected.indexOf(' ');
    final verb = space < 0 ? selected : selected.substring(0, space);
    final spec = space < 0 ? '' : selected.substring(space + 1);
    switch (verb) {
      case '/model':
        agent.select(spec);
        if (catalog.split(spec) != null &&
            !agent.config.aliases.containsKey(spec)) {
          final known = catalog.known(using: agent.using).contains(spec);
          if (!known) {
            // A custom ID is kept so the list offers it again.
            agent.config.favor(spec);
            agent.config.save();
          }
        }
        switched();
      case 'default':
        agent.config.data['defaultModel'] = spec;
        agent.config.favor(spec);
        agent.config.save();
        notice(l('Default model: $spec.', '默认模型已设为 $spec。'));
      case 'favorite':
        final list = agent.config.favorites;
        agent.config.data['favorites'] = list.contains(spec)
            ? [
                for (final f in list)
                  if (f != spec) f,
              ]
            : [...list, spec];
        agent.config.save();
        await modelPicker(filter: pickerFilter, initial: spec);
      case 'refresh':
        notice(l('Refreshing model lists…', '正在刷新模型列表…'));
        final results = await Future.wait([
          for (final c in catalog.visible(using: using))
            if (c.discovery && c.ready(agent.env))
              catalog.refresh(c).then((d) => '${c.name} ${d.status}'),
        ]);
        notice(
          results.isEmpty
              ? l('Nothing to refresh.', '没有可刷新的连接。')
              : results.join(' · '),
        );
        await modelPicker(filter: pickerFilter);
      case 'edit':
        await editModel(spec);
        await modelPicker(filter: pickerFilter, initial: spec);
      case '/connect':
        await connect();
    }
  }

  /// The filter of the picker that just closed, to reopen it as it was.
  String get pickerFilter => lastFilter;

  /// `/connect`: add a gateway or local endpoint, then pick a model on it.
  Future<void> connect() async {
    final setup = Setup(agent.config, agent.catalog, TuiSetupUi(this));
    final added = await setup.addConnection();
    if (added == null) return;
    final spec = await setup.chooseModel(added.name);
    if (spec == null) return;
    setup.remember(spec);
    agent.select(spec);
    switched();
  }

  /// Overrides for one model: context, output limit, prices and an alias.
  /// Only values that differ from what the endpoint reported are stored.
  Future<void> editModel(String spec) async {
    final config = agent.config, catalog = agent.catalog;
    if (config.aliases[spec] is Map) spec = config.aliases[spec]['model'];
    final parts = catalog.split(spec);
    if (parts == null) return;
    final (c, id) = parts;
    final ui = TuiSetupUi(this);
    while (true) {
      final own = Json.from(config.modelSettings[spec] ?? {});
      final info = catalog.info(c, id);
      String source(String key, int? reported) => own[key] != null
          ? l('${own[key]} (yours)', '${own[key]}（你设置的）')
          : reported != null
          ? l('$reported (from the endpoint)', '$reported（接口返回）')
          : l('unknown', '未知');
      final prices = own['prices'] as Map?;
      final aliases = [
        for (final e in config.aliases.entries)
          if ((e.value as Map)['model'] == spec) e.key,
      ];
      final manual =
          (config.connections[c.name]?['models'] as List?)?.contains(id) ??
          false;
      final field = await ui.pick(spec, [
        Choice(
          l('Context window', '上下文长度'),
          'contextWindow',
          detail: source('contextWindow', info?.contextWindow),
        ),
        Choice(
          l('Max output tokens', '最大输出'),
          'maxOutputTokens',
          detail: source('maxOutputTokens', info?.maxOutputTokens),
        ),
        Choice(
          l('Prices in/out (USD per million)', '价格 入/出（美元/百万 token）'),
          'prices',
          detail: prices != null
              ? '${prices['inputPerMillion']} / ${prices['outputPerMillion']}'
              : info?.inputPrice != null
              ? l(
                  '${priceLabel(info!)} (from the endpoint)',
                  '${priceLabel(info)}（接口返回）',
                )
              : l(
                  'not set; /status cost and cost limits need it',
                  '未设置；/status 的费用估算和费用上限需要它',
                ),
        ),
        Choice(
          l('Alias', '别名'),
          'alias',
          detail: aliases.isEmpty ? l('none', '无') : aliases.join(', '),
        ),
        Choice(
          l('Check it', '验证'),
          'check',
          detail: l(
            'one real request, up to 16 output tokens; billed',
            '发一条真实请求，最多 16 个输出 token，会计费',
          ),
        ),
        if (own.isNotEmpty)
          Choice(l('Reset to reported values', '恢复为接口返回的值'), 'reset'),
        if (manual)
          Choice(l('Remove this hand-added model', '从手动列表移除'), 'remove'),
        Choice(l('Done', '完成'), 'done'),
      ], hint: l('Enter edit · Esc back', 'Enter 修改 · Esc 返回'));
      if (field == null || field == 'done') return;
      switch (field) {
        case 'contextWindow' || 'maxOutputTokens':
          final typed = await ui.text(
            l('$field (empty clears your value)', '$field（留空则清除你设置的值）'),
          );
          if (typed == null) continue;
          final n = int.tryParse(typed.replaceAll(RegExp(r'[_,]'), ''));
          if (typed.isEmpty) {
            own.remove(field);
          } else if (n != null && n > 0) {
            own[field] = n;
          } else {
            ui.say(l('Expected a positive whole number.', '请输入正整数。'));
            continue;
          }
        case 'prices':
          final typed = await ui.text(
            l(
              'Input and output USD per million tokens, e.g. 3 15 (empty clears)',
              '输入、输出每百万 token 的美元价格，例如 3 15（留空则清除）',
            ),
          );
          if (typed == null) continue;
          final parts = typed
              .split(RegExp(r'[\s/,]+'))
              .where((s) => s.isNotEmpty)
              .toList();
          if (typed.isEmpty) {
            own.remove('prices');
            own['limits']?.remove('turnCost');
          } else if (parts.length == 2 &&
              parts.every((p) => (num.tryParse(p) ?? -1) >= 0)) {
            own['prices'] = {
              'currency': 'USD',
              'inputPerMillion': num.parse(parts[0]),
              'outputPerMillion': num.parse(parts[1]),
            };
          } else {
            ui.say(l('Expected two numbers.', '请输入两个数字。'));
            continue;
          }
        case 'alias':
          final typed = await ui.text(l('Alias name', '别名'));
          if (typed == null || typed.isEmpty) continue;
          try {
            config.aliases[checkedName(typed)] = <String, dynamic>{
              'model': spec,
            };
            config.save();
          } on FormatException catch (e) {
            ui.say(e.message);
          }
          continue;
        case 'check':
          final setup = Setup(config, catalog, ui);
          final problem = await setup.probe(spec);
          ui.say(problem == null ? '✓ $spec' : '✗ $spec  $problem');
          continue;
        case 'reset':
          own.clear();
        case 'remove':
          final stored = config.connections[c.name];
          stored['models'] = [
            for (final m in stored['models'] as List)
              if (m != id) m,
          ];
          config.data['favorites'] = [
            for (final f in config.favorites)
              if (f != spec) f,
          ];
          config.save();
          return;
      }
      if (own.isEmpty) {
        config.modelSettings.remove(spec);
      } else {
        config.validateOverrides(own, 'models.$spec');
        config.modelSettings[spec] = own;
      }
      config.save();
      if (agent.modelName == spec && agent.profile['profile'] == null)
        agent.select(spec);
    }
  }

  /// Ctrl+P: the next favorite.
  void cycleFavorite() {
    final next = agent.nextFavorite();
    if (next == null) {
      notice(
        l(
          'No favorites yet. Press Ctrl+F in /model to add one.',
          '还没有常用模型。在 /model 里按 Ctrl+F 添加。',
        ),
      );
      return;
    }
    agent.select(next);
    final list = agent.config.favorites;
    notice(
      l(
        '★ ${list.indexOf(next) + 1}/${list.length} $next. Applies from the next message.',
        '★ 常用 ${list.indexOf(next) + 1}/${list.length}：$next，从下一条消息起生效。',
      ),
    );
  }

  Future<void> handlePause() async {
    final session = agent.session;
    final pause = session?.transcript.pause;
    if (session == null || pause == null) return;
    final reason = pause['reason'];
    if (reason == 'awaitingApproval') {
      // Back to the approval that was open when harness stopped. Resuming
      // proposes the call again; nothing runs until you choose.
      notice(
        l(
          'This session stopped while waiting for your approval. Review it again:',
          '这个会话退出时还在等你审批，请重新确认：',
        ),
      );
      await agent.turn('', resume: true);
      return;
    }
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
          '${l('Turn paused', '本轮已暂停')}: ${pauseLabel(reason, l)}',
          [
            Option(
              token
                  ? l('Add tokens', '追加 token')
                  : cost
                  ? l('Add budget', '追加预算')
                  : l('Retry', '重试'),
              'resume',
              key: token
                  ? 't'
                  : cost
                  ? 'c'
                  : 'r',
            ),
            Option(l('Stop this turn', '结束这一轮'), 'stop', key: 'x'),
          ],
          detail: l(
            'Tokens used: ${agent.usage(pause['runId']).$1 + agent.usage(pause['runId']).$2}',
            '已用 token：${agent.usage(pause['runId']).$1 + agent.usage(pause['runId']).$2}',
          ),
        ),
      );
      if (action == null) return;
      if (action == 'stop') {
        await session.cancelPaused(newId());
        notice(l('Turn cancelled.', '本轮已取消。'));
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
        var prompt = l(
          'Amount (Enter for $fallback)',
          '数量（Enter 使用 $fallback）',
        );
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
          prompt = l(
            'Enter a positive ${token ? 'integer' : 'amount'}',
            '请输入一个正${token ? '整数' : '数'}',
          );
        }
      }
    }
    await agent.turn('', resume: true);
  }
}

/// Setup prompts as overlays in the full-screen UI.
class TuiSetupUi implements SetupUi {
  final ConversationScreen screen;
  TuiSetupUi(this.screen);
  @override
  Lang get l => screen.l;
  @override
  void say(String text) => screen.notice(text);
  @override
  Future<String?> text(String prompt, {String fallback = ''}) async {
    final answer = await screen.choose(
      Picker(
        fallback.isEmpty
            ? prompt
            : l('$prompt (Enter: $fallback)', '$prompt（回车使用 $fallback）'),
        [],
        textInput: true,
      ),
    );
    if (answer == null) return null;
    return answer.trim().isEmpty ? fallback : answer.trim();
  }

  @override
  Future<String?> pick(
    String title,
    List<Choice> choices, {
    String? initial,
    String hint = '',
  }) => screen.choose(
    Picker(
      title,
      [
        for (final c in choices)
          c.heading
              ? Option(c.label, '', heading: true, enabled: false)
              : Option(c.label, c.value, cells: [c.label, c.detail]),
      ],
      initial: initial,
      hint: hint.isEmpty
          ? l('Enter choose · Esc cancel', 'Enter 确认 · Esc 取消')
          : hint,
    ),
  );

  @override
  Future<String?> pickModel(
    String title,
    List<ModelEntry> models, {
    String? initial,
    required String Function(String id) custom,
  }) async {
    final picked = await screen.choose(
      Picker(
        title,
        [
          for (final m in models)
            Option(
              m.spec,
              m.spec,
              cells: [
                m.info.id,
                windowLabel(m.info.contextWindow),
                priceLabel(m.info),
                m.source == 'manual'
                    ? l('added by hand', '手动')
                    : (m.info.name ?? ''),
              ],
            ),
        ],
        filterable: true,
        fuzzy: true,
        initial: initial,
        custom: (text) => RegExp(r'^\S+$').hasMatch(text.trim())
            ? Option(
                custom(text.trim()),
                custom(text.trim()),
                cells: [
                  l('Use custom ID', '使用自定义 ID'),
                  '',
                  '',
                  custom(text.trim()),
                ],
              )
            : null,
        header: [
          l('model', '模型'),
          l('context', '上下文'),
          l('price in/out', '价格 入/出'),
          '',
        ],
        hint: l(
          'type to search · Enter use · Esc back',
          '输入搜索 · Enter 使用 · Esc 返回',
        ),
      ),
    );
    return picked;
  }
}
