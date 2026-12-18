import 'dart:async';
import 'dart:convert';
import 'package:flutter_agent_harness/policy_host.dart';
import 'package:flutter_agent_harness/questions.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:path/path.dart' as p;
import 'conversation.dart';
import 'task_picker.dart';
import 'approval_preview.dart' show resourceLabel;
import 'l10n.dart';
import 'catalog.dart';
import 'config.dart';
import 'init.dart';
import 'controller.dart';
import 'sessions.dart';
import 'slash.dart';
import 'text_width.dart';
import 'welcome.dart';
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

/// Keys shown by `?` and `/help`.
String keyHelp(Lang l, {bool Function(String)? available}) {
  final rows = [
    ('Enter', l('Send or steer a running turn', '发送或引导当前轮')),
    ('Alt+Enter', l('Queue a follow-up during a turn', '本轮结束后发送')),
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
      l(
        'Cycle default → acceptEdits → plan → bypassPermissions',
        '切换 default → acceptEdits → plan → bypassPermissions',
      ),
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
    for (final c in slashUsage.keys.where(
      (c) => c != '/quit' && (available?.call(c) ?? true),
    ))
      '${padCells(slashUsage[c]!, usage + 2)}${slashHelp(c, l)}',
    '',
    l('default asks before file writes and commands.', 'default：写文件和执行命令前需确认。'),
    l(
      'Select bypassPermissions in /permissions and press Enter once to apply it to the next turn.',
      '在 /permissions 菜单选中 bypassPermissions，按一次 Enter 即可应用到下一轮。',
    ),
  ].join('\n');
}

extension ConversationActions on ConversationScreen {
  Future<void> command(String message) async {
    final words = message == '?' ? const ['?'] : parseSlash(message);
    if (words.first != '?') await agent.checkCommand(words.first);
    if (agent.active != null) {
      if (![
            '/permissions',
            '/model',
            '/provider',
            '/status',
            '/usage',
            '/config',
            '/help',
            '/rules',
            '/sessions',
            '/tasks',
            '/team',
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
    if (words.first == '/permissions') {
      await agent.permissions(TuiSetupUi(this), mode: words.elementAtOrNull(1));
      return;
    }
    if (words.length == 1 || words.first == '/rules' && words.length == 2) {
      message = words.join(' ');
    }
    final options = <Option>[];
    String title, subtitle = '', hint = '';
    var header = <String>[];
    List<(String, String, String)> Function(Option)? preview;
    switch (message) {
      case '/team':
        final rows = await agent.listTeamWork();
        if (rows.isEmpty) {
          notice('No shared work.');
          return;
        }
        final selected = await choose(
          Picker(
            'Shared work',
            [
              for (final row in rows)
                Option(
                  "${row['id']} · ${row['state']}",
                  row['id'] as String,
                  data: row,
                ),
            ],
            filterable: true,
            preview: (option) => [
              if ((option.data as Json)['output'] case final String text)
                ('Result', jsonEncode(text), 'text'),
            ],
            hint: 'Enter details · Esc close',
          ),
        );
        if (selected != null) {
          final row = rows.firstWhere((row) => row['id'] == selected);
          await choose(
            Picker(
              clean(selected),
              [Option('Close', 'close')],
              kind: PickerKind.help,
              detail: clean(row['output'] as String? ?? row['state'] as String),
              wrapDetail: true,
              hint: 'Esc close',
            ),
          );
        }
        return;
      case '/tasks':
        await showTasks();
        return;
      case '/agents':
        if (agent.connectSession != null) {
          notice('Start with --agent NAME or --standalone to select an agent.');
          return;
        }
        title = 'Named agents';
        hint = 'Enter select · Esc cancel';
        for (final member in agent.config.agents.values) {
          options.add(
            Option('${member.name}  ${member.model}', '/agents ${member.name}'),
          );
        }
      case '/agent':
        await choose(
          Picker(
            'Active agent',
            [Option('Close', 'close')],
            kind: PickerKind.help,
            detail: agent.memberDetails,
            hint: 'Esc close',
          ),
        );
        return;
      case '/model':
        if (agent.member != null) {
          notice('Use /agents to choose another member.');
          return;
        }
        await modelPicker();
        return;
      case '/connect':
        await connect();
        return;
      case final m when m.startsWith('/connect '):
        await agent.replaceConnectionKey(
          parseSlash(m)[1],
          Setup(agent.config, agent.catalog, TuiSetupUi(this)),
        );
        return;
      case '/provider':
        // As designed, an alias of /model that opens the list.
        await modelPicker();
        return;
      case '/branch':
        await branchPicker();
        return;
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
                  if (s.branchPoint != null)
                    l('Branch at #${s.branchPoint}', '分支 #${s.branchPoint}'),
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
            detail: keyHelp(l, available: agent.commandAvailable),
            hint: l('↑↓ scroll · Esc close', '↑↓ 滚动 · Esc 关闭'),
          ),
        );
        return;
      case '/config':
        final data = jsonDecode(
          agent.config.show(
            active: {
              ...agent.description,
              'permissionMode': agent.permissionMode,
            },
          ),
        );
        info(l('Configuration', '配置'), data);
        return;
      case final m when m.startsWith('/provider '):
        await providerPicker(parseSlash(m)[1]);
        return;
      default:
        final previousMember = agent.member;
        try {
          await agent.slash(message);
        } on AmbiguousModel {
          // Several models match: let the user pick among them.
          await modelPicker(filter: parseSlash(message)[1]);
          return;
        } finally {
          if (!identical(previousMember, agent.member)) {
            intro
              ..clear()
              ..add(WelcomeBlock.of(agent));
            replay();
          }
        }
        if (words.first == '/archive') {
          intro
            ..clear()
            ..add(WelcomeBlock.of(agent));
          replay();
        } else if (message == '/new' || message.startsWith('/resume ')) {
          replay();
        }
        return;
    }
    final selected = await choose(
      Picker(
        title,
        options,
        kind: message.startsWith('/rules') ? PickerKind.rules : PickerKind.list,
        releaseInputOnAnswer: message == '/agents',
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
    if (selected.startsWith('/rules revoke ') && !await confirmRevoke()) return;
    if (selected.startsWith('/agents ')) {
      await command(selected);
      return;
    }
    await agent.slash(selected);
    if (selected.startsWith('/resume ')) replay();
  }

  Future<void> branchPicker() async {
    final rows = agent.rows;
    final options = <Option>[];
    for (final row in rows.reversed) {
      final text = Session.messageAt(row);
      if (text == null) continue;
      final fromModel = row['type'] == 'modelResponded';
      final role = fromModel ? l('Assistant', '助手') : l('You', '你');
      final visible = clean(fromModel ? text : visibleMessage(text));
      final sequence = row['sequence'].toString();
      options.add(
        Option(
          visible,
          sequence,
          cells: [
            sequence,
            role,
            fitCells(visible.replaceAll(RegExp(r'\s+'), ' ').trim(), 58),
          ],
        ),
      );
    }
    if (options.isEmpty) {
      notice(l('No messages to branch from.', '没有可以创建分支的消息。'));
      return;
    }
    final selected = await choose(
      Picker(
        l('Branch from message', '从消息创建分支'),
        options,
        filterable: true,
        hint: l('Enter select · Esc cancel', 'Enter 选择 · Esc 取消'),
      ),
    );
    if (selected == null) return;
    final point = options.singleWhere((option) => option.value == selected);
    final confirmed = await choose(
      Picker(
        l(
          'Create a branch through message $selected?',
          '创建截至消息 $selected 的分支？',
        ),
        [
          Option(l('Cancel', '取消'), 'no', key: 'n'),
          Option(l('Create branch', '创建分支'), 'yes', key: 'y'),
        ],
        kind: PickerKind.confirm,
        detail: l(
          'Branching history does not undo workspace changes. Existing changes on disk persist.',
          '创建历史分支不会撤销工作区更改。磁盘上已有的更改会保留。',
        ),
        subtitle: point.cells.last,
        hint: l(
          '↑↓ move · Enter select · y create · n or Esc cancel',
          '↑↓ 移动 · Enter 选择 · y 创建 · n 或 Esc 取消',
        ),
      ),
    );
    if (confirmed != 'yes') return;
    final branch = agent.store.branch(
      agent.workspace,
      rows.first['sessionId'] as String,
      int.parse(selected),
    );
    await agent.switchSession(branch);
    replay();
    final id = p.basename(branch.path);
    notice(l('Opened branch session $id.', '已打开分支会话 $id。'));
  }

  Future<bool> confirmRevoke() async =>
      await choose(
        Picker(
          l('Revoke this permission?', '撤销这条授权？'),
          [
            Option(l('Keep current setting', '保持不变'), 'no', key: 'n'),
            Option(l('Confirm', '确认'), 'yes', key: 'y'),
          ],
          kind: PickerKind.confirm,
          hint: l(
            '↑↓ move · Enter select · y confirm · n or Esc cancel',
            '↑↓ 移动 · Enter 选择 · y 确认 · n 或 Esc 取消',
          ),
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
    if (!c.ready(agent.env)) return l('API key required', '需要 API 密钥');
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
  /// `/provider NAME`: the model list, at that connection's group.
  Future<void> providerPicker(String name) async {
    final c = agent.catalog.connection(name);
    if (c == null) {
      notice(l('Unknown connection $name.', '没有名为 $name 的连接。'));
      return;
    }
    if (c.discovery &&
        c.ready(agent.env) &&
        agent.catalog.cache.entry(c) == null)
      await agent.catalog.refresh(c);
    final models = agent.catalog.models(agent.catalog.connection(name) ?? c);
    final first = models
        .where((m) => !agent.config.favorites.contains(m.spec))
        .firstOrNull;
    await modelPicker(
      initial: first?.spec ?? models.firstOrNull?.spec,
      // A long list is folded; opened here so the highlight can land on it.
      expanded: models.length > 20 ? {name} : const {},
    );
  }

  Future<void> modelPicker({
    String filter = '',
    String? initial,
    Set<String> expanded = const {},
    Set<String> unfiltered = const {},
  }) async {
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
      bool local = false,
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
          info?.inputPrice == null && local
              ? l('local', '本地')
              : info == null
              ? '—'
              : priceLabel(info),
          [
            if (spec == agent.config.defaultModel) l('default', '默认'),
            note,
          ].where((s) => s.isNotEmpty).join(' · '),
        ],
      );
    }

    (Connection, String)? target(String spec) => catalog.split(
      agent.config.aliases[spec] is Map
          ? agent.config.aliases[spec]['model'] as String
          : spec,
    );
    ModelInfo? infoOf(String spec) {
      final parts = target(spec);
      return parts == null ? null : catalog.info(parts.$1, parts.$2);
    }

    // Verified: an explicit check answered with the connection's current
    // settings. Unchecked: added by hand and never answered a check.
    String checkNote(String spec) {
      final parts = target(spec);
      if (parts == null) return '';
      final (c, id) = parts;
      if (catalog.verified(c, id)) return l('verified', '已验证');
      return catalog.info(c, id) == null ? l('unchecked', '未验证') : '';
    }

    String reason(ModelInfo m) => switch (m.hidden) {
      'tools' => l('no tool calls', '不支持工具调用'),
      'chat' => l('not a chat model', '非对话模型'),
      _ => '',
    };

    final options = <Option>[];
    if (favorites.isNotEmpty) {
      options.add(
        Option(l('★ Favorites', '★ 常用'), '', heading: true, enabled: false),
      );
      for (final f in favorites) {
        final alias = agent.config.aliases[f];
        options.add(
          row(
            f,
            infoOf(f),
            [
              if (alias is Map) '→ ${alias['model']}',
              checkNote(f),
            ].where((s) => s.isNotEmpty).join(' · '),
          ),
        );
      }
    }
    // Groups: the current connection, then official services, gateways and
    // local servers, so search results rank the same way.
    final groups = catalog.visible(using: using).indexed.toList()
      ..sort((a, b) {
        int rank(Connection c) => c.name == using
            ? 0
            : switch (c.kind) {
                'native' => 1,
                'gateway' => 2,
                _ => 3,
              };
        final r = rank(a.$2) - rank(b.$2);
        return r != 0 ? r : a.$1 - b.$1;
      });
    final now = catalog.now();
    for (final (_, c) in groups) {
      final showAll = unfiltered.contains(c.name);
      final models = catalog.models(c, all: showAll);
      final filtered = catalog.hiddenCount(c);
      options.add(
        Option(
          '${c.name} · ${protocolNames[c.protocol]} · ${groupNote(c, models.length - (showAll ? filtered : 0))}',
          '/connection ${c.name}',
          group: true,
        ),
      );
      final open = expanded.contains(c.name);
      final fold = models.length > 20 && !open;
      // Models released over a year ago fold under one row unless opened.
      final old = fold || open
          ? 0
          : models.where((m) => olderThanAYear(m.info, now)).length;
      for (final m in models) {
        if (favorites.contains(m.spec)) continue;
        options.add(
          row(
            m.spec,
            m.info,
            [
              checkNote(m.spec),
              if (m.source == 'manual') l('added by hand', '手动'),
              reason(m.info),
              if (c.kind == 'local' && !c.ready(agent.env))
                l('unavailable', '暂不可用'),
            ].where((s) => s.isNotEmpty).join(' · '),
            searchOnly: fold || old > 0 && olderThanAYear(m.info, now),
            label: '${c.name}/${m.info.id}',
            local: c.kind == 'local',
          ),
        );
      }
      if (old > 0)
        options.add(
          Option(
            l('  … $old older models', '  … 另外 $old 个较旧的型号'),
            'expand ${c.name}',
            cells: [
              l('  … $old older models', '  … 另外 $old 个较旧的型号'),
              '',
              '',
              l('Enter to show', 'Enter 展开'),
            ],
          ),
        );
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
      if (filtered > 0) {
        final label = showAll
            ? l('  Hide the $filtered filtered out', '  收起 $filtered 个已筛除的')
            : l(
                '  Show all ${models.length + filtered} ($filtered filtered out: no tool calls or not chat)',
                '  显示全部 ${models.length + filtered} 个（含 $filtered 个不支持工具调用或非对话的）',
              );
        // No table cells: the long label must not widen the model column.
        options.add(Option(label, 'all ${c.name}'));
      }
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
    List<Option> custom(String text) {
      final query = text.trim();
      if (!RegExp(r'^\S+$').hasMatch(query)) return const [];
      // `conn/ID` names its connection; anything else is an ID for the
      // current one.
      final parts = catalog.split(query);
      final target = parts?.$1.name ?? (agent.demo ? null : using);
      final id = parts?.$2 ?? query;
      final others = [
        for (final c in catalog.visible(using: using))
          if (c.name != target) c.name,
      ];
      return [
        if (target != null)
          Option(
            '$target/$id',
            '/model $target/$id',
            data: '$target/$id',
            cells: [
              l('  Use custom ID', '  使用自定义 ID'),
              '',
              '',
              l('$id on $target', '在 $target 上使用 $id'),
            ],
          ),
        if (others.isNotEmpty)
          Option(
            l('Use on another connection…', '在其他连接上使用…'),
            'other $id',
            cells: [
              l('  Use on another connection…', '  在其他连接上使用…'),
              '',
              '',
              others.take(4).join(' · ') + (others.length > 4 ? ' …' : ''),
            ],
          ),
      ];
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
          'Enter switch · Tab default · Ctrl+F ★ · Ctrl+R refresh · → edit (on a group: connection) · Ctrl+Enter custom ID once · Esc',
          'Enter 切换 · Tab 设为默认 · Ctrl+F ★ · Ctrl+R 刷新 · → 详情（组标题上：连接设置）· Ctrl+Enter 自定义 ID 只用一次 · Esc',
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
          'ctrl+enter': 'once',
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
      case 'once':
        // Ctrl+Enter: switch without keeping a custom ID in the favorites.
        agent.select(spec);
        switched();
      case 'other':
        final targets = [
          for (final c in catalog.visible(using: using))
            if (c.name != using) c,
        ];
        final name = await choose(
          Picker(l('Use $spec on…', '在哪个连接上使用 $spec？'), [
            for (final c in targets)
              Option(
                c.name,
                c.name,
                cells: [
                  c.name,
                  '${protocolNames[c.protocol]}',
                  c.keyless || c.ready(agent.env)
                      ? ''
                      : l('API key required', '需要 API 密钥'),
                ],
              ),
          ], hint: l('Enter use · Esc back', 'Enter 使用 · Esc 返回')),
        );
        if (name == null) {
          await modelPicker(filter: pickerFilter);
          return;
        }
        final chosen = '$name/$spec';
        agent.select(chosen);
        agent.config.favor(chosen);
        agent.config.save();
        switched();
      case 'all':
        final open = !unfiltered.contains(spec);
        await modelPicker(
          filter: pickerFilter,
          expanded: expanded,
          unfiltered: open
              ? {...unfiltered, spec}
              : {
                  for (final n in unfiltered)
                    if (n != spec) n,
                },
          initial: 'all $spec',
        );
      case '/connection':
        await connectionSettings(spec);
        await modelPicker(
          filter: pickerFilter,
          expanded: expanded,
          unfiltered: unfiltered,
          initial: '/connection $spec',
        );
      case 'expand':
        await modelPicker(
          filter: pickerFilter,
          unfiltered: unfiltered,
          expanded: {...expanded, spec},
          initial: catalog
              .models(catalog.connection(spec)!)
              .where((m) => olderThanAYear(m.info, catalog.now()))
              .firstOrNull
              ?.spec,
        );
      case 'edit':
        await editModel(spec);
        await modelPicker(filter: pickerFilter, initial: spec);
      case '/connect':
        await connect();
    }
  }

  /// A connection group's address, protocol and API key settings.
  Future<void> connectionSettings(String name) async {
    if (agent.catalog.connection(name) == null) return;
    await Setup(
      agent.config,
      agent.catalog,
      TuiSetupUi(this),
    ).editConnection(name);
    if (agent.using == name)
      try {
        agent.select(agent.profile['profile'] ?? agent.modelName);
      } on FormatException catch (e) {
        notice(e.message);
      }
  }

  /// The filter of the picker that just closed, to reopen it as it was.
  String get pickerFilter => lastFilter;

  /// `/connect`: add a gateway or local endpoint, then check the models to
  /// keep in the favorites. Skipping is fine: every model can be searched
  /// in /model anyway.
  Future<void> connect() async {
    final setup = Setup(agent.config, agent.catalog, TuiSetupUi(this));
    final added = await setup.addConnection();
    if (added == null) return;
    final chosen = await setup.chooseModels(added.name);
    if (chosen == null || chosen.isEmpty) {
      if (agent.catalog.connection(added.name) != null)
        notice(
          l(
            'Connection ${added.name} is ready. Its models can be searched in /model.',
            '连接 ${added.name} 已可用，以后在 /model 里搜索它的模型。',
          ),
        );
      return;
    }
    for (final spec in chosen) {
      agent.config.favor(spec);
    }
    agent.config.save();
    agent.select(chosen.first);
    notice(
      l(
        '★ Added ${chosen.length} to favorites: ${chosen.join(', ')}. Ctrl+P cycles them.',
        '★ 已加入常用 ${chosen.length} 个：${chosen.join('、')}。用 Ctrl+P 轮换。',
      ),
    );
    switched();
  }

  /// The full-screen first run: choose a connection, then a model, over the
  /// offline demo. Returns false when the user left with Esc; nothing is
  /// saved then.
  Future<bool> firstRun() async {
    final setup = Setup(agent.config, agent.catalog, TuiSetupUi(this));
    final spec = await setup.run(firstRun: true);
    agent.setupPending = false;
    if (spec == null) {
      agent.setupCancelled = true;
      return false;
    }
    if (spec != 'scripted') {
      try {
        agent.select(spec);
      } on FormatException catch (e) {
        // The key is not exported yet. The choice is saved for the next
        // start; until then the offline demo stays on.
        notice(
          l(
            '${e.message} The demo stays on until you restart harness.',
            '${e.message} 在重新启动 harness 之前，先继续使用演示。',
          ),
        );
        changed?.call();
        return true;
      }
    }
    final card = WelcomeBlock.of(agent);
    for (final list in [intro, blocks]) {
      final i = list.indexWhere((b) => b is WelcomeBlock);
      if (i >= 0) list[i] = card;
      list.removeWhere(
        (b) => b.kind == BlockKind.notice && b.text == agent.startupNote,
      );
    }
    agent.startupNote = null;
    changed?.call();
    if (spec == 'scripted') return true;
    // Other connections with a key are listed in the background, so their
    // models can be searched without configuring each one.
    final others = agent.catalog
        .visible(using: agent.using)
        .where(
          (c) =>
              c.name != agent.using &&
              c.discovery &&
              c.ready(agent.env) &&
              agent.catalog.cache.entry(c) == null,
        )
        .toList();
    if (others.isNotEmpty)
      unawaited(
        agent.catalog.fetchMissing(using: agent.using).then((_) {
          final found = [
            for (final c in others)
              if (agent.catalog.models(c).isNotEmpty)
                l(
                  '${agent.catalog.models(c).length} models on ${c.name}',
                  '${c.name} 上的 ${agent.catalog.models(c).length} 个模型',
                ),
          ];
          if (found.isNotEmpty)
            notice(
              l(
                '${found.join(', ')} can be searched in /model too.',
                '${found.join('、')}也已经可以在 /model 里搜索。',
              ),
            );
        }, onError: (_) {}),
      );
    return true;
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
      final now = catalog.connection(c.name) ?? c;
      final status = [
        info == null
            ? l('source: added by hand', '来源：手动添加')
            : l('source: model list', '来源：模型列表'),
        catalog.verified(now, id)
            ? l('verified', '已验证')
            : l('unchecked', '未验证'),
      ].join(' · ');
      final field = await ui.pick(spec, subtitle: status, [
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
          l('Streaming', '流式'),
          'stream',
          detail: own['stream'] == null
              ? l(
                  'follows the connection (${c.stream ? 'on' : 'off'})',
                  '跟随连接（${c.stream ? '开' : '关'}）',
                )
              : own['stream'] == true
              ? l('on (yours)', '开（你设置的）')
              : l('off (yours)', '关（你设置的）'),
        ),
        Choice(
          l('Instructions file', '说明文件'),
          'instructionsFile',
          detail: own['instructionsFile'] ?? l('none', '无'),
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
        if (config.connections.containsKey(c.name))
          Choice(
            l('Connection ${c.name}…', '连接 ${c.name}…'),
            'connection',
            detail: l('address, protocol, API key', '地址、协议、API 密钥'),
          ),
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
        case 'stream':
          final picked = await ui.pick(l('Streaming', '流式'), [
            Choice(l('Follow the connection', '跟随连接'), 'follow'),
            Choice(l('On', '开'), 'on'),
            Choice(l('Off', '关'), 'off'),
          ]);
          if (picked == null) continue;
          if (picked == 'follow') {
            own.remove('stream');
          } else {
            own['stream'] = picked == 'on';
          }
        case 'instructionsFile':
          final typed = await ui.text(
            l(
              'Instructions file, relative to the config file (empty clears)',
              '说明文件路径，相对于配置文件（留空则清除）',
            ),
          );
          if (typed == null) continue;
          if (typed.isEmpty) {
            own.remove('instructionsFile');
          } else {
            own['instructionsFile'] = typed;
          }
        case 'connection':
          await Setup(config, catalog, ui).editConnection(c.name);
          continue;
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
          catalog.cache.check(
            catalog.connection(c.name) ?? c,
            id,
            ok: problem == null,
            at: catalog.now(),
          );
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

  /// Ctrl+P: the next favorite; Shift+Ctrl+P ([step] -1) the previous.
  void cycleFavorite([int step = 1]) {
    final next = agent.nextFavorite(step);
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
    flashStatus(
      l(
        '$next  ★ ${list.indexOf(next) + 1}/${list.length} · Ctrl+P next · Shift+Ctrl+P previous',
        '$next  ★ ${list.indexOf(next) + 1}/${list.length} 常用 · Ctrl+P 下一个 · Shift+Ctrl+P 上一个',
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
      final usage = agent.reportedUsage(pause['runId']);
      final action = await choose(
        Picker('${l('Turn paused', '本轮已暂停')}: ${pauseLabel(reason, l)}', [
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
        ], detail: usage.label(l)),
      );
      if (action == null) return;
      if (action == 'stop') {
        final turn = await session.cancelPaused(newId(), onInputStatus: event);
        notice(l('Turn cancelled.', '本轮已取消。'));
        if (turn != null) agent.showTurnUsageFooter(turn);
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
  Future<T> session<T>(Future<T> Function() body) => body();
  @override
  Future<String?> text(
    String prompt, {
    String fallback = '',
    String? ctrlT,
    bool secret = false,
  }) async {
    final answer = await screen.choose(
      Picker(
        fallback.isEmpty
            ? prompt
            : l('$prompt (Enter: $fallback)', '$prompt（回车使用 $fallback）'),
        [],
        textInput: true,
        secret: secret,
        actions: {'ctrl+t': ?ctrlT},
      ),
    );
    if (answer != null && answer == ctrlT) return answer;
    if (answer == null) return null;
    return answer.trim().isEmpty ? fallback : answer.trim();
  }

  @override
  Future<String?> pick(
    String title,
    List<Choice> choices, {
    String? initial,
    String hint = '',
    String subtitle = '',
    bool arrowKeys = false,
  }) => screen.choose(
    Picker(
      title,
      [
        for (final c in choices)
          c.heading
              ? Option(c.label, '', heading: true, enabled: false)
              : Option(
                  c.label,
                  c.value,
                  key: c.key,
                  cells: arrowKeys && c.detail.isEmpty
                      ? []
                      : [c.label, c.detail],
                ),
      ],
      initial: initial,
      subtitle: subtitle,
      hint: hint.isEmpty
          ? arrowKeys
                ? l(
                    '↑↓ move · Enter select · Esc cancel',
                    '↑↓ 移动 · Enter 选择 · Esc 取消',
                  )
                : l('Enter choose · Esc cancel', 'Enter 确认 · Esc 取消')
          : hint,
    ),
  );

  @override
  Future<String?> pickModel(
    String title,
    List<ModelEntry> models, {
    String? initial,
    required String Function(String id) custom,
    List<ModelEntry> hidden = const [],
  }) async {
    var all = false, filter = '';
    String? at = initial;
    while (true) {
      final picker = Picker(
        title,
        [
          for (final m in [...models, if (all) ...hidden]) _row(m),
          if (hidden.isNotEmpty) _showAll(models, hidden, all),
        ],
        filterable: true,
        fuzzy: true,
        initial: at,
        initialFilter: filter,
        subtitle: _filteredNote(hidden, all),
        custom: (text) => [
          if (RegExp(r'^\S+$').hasMatch(text.trim()))
            Option(
              custom(text.trim()),
              custom(text.trim()),
              cells: [
                l('Use custom ID', '使用自定义 ID'),
                '',
                '',
                custom(text.trim()),
              ],
            ),
        ],
        header: _header,
        hint: l(
          'type to search · Enter use${hidden.isEmpty ? '' : ' · Ctrl+H ${all ? 'filter' : 'show all'}'} · Esc back',
          '输入搜索 · Enter 使用${hidden.isEmpty ? '' : ' · Ctrl+H ${all ? '收起' : '显示全部'}'} · Esc 返回',
        ),
        actions: {if (hidden.isNotEmpty) 'ctrl+h': ':all'},
      );
      final picked = await screen.choose(picker);
      if (picked != ':all') return picked;
      all = !all;
      filter = picker.filter;
      at = ':all';
    }
  }

  @override
  Future<List<String>?> pickMany(
    String title,
    List<ModelEntry> models, {
    String hint = '',
    List<ModelEntry> hidden = const [],
  }) async {
    var all = false, filter = '';
    final checked = <String>{};
    String? at;
    while (true) {
      final picker = Picker(
        title,
        [
          for (final m in [
            ...models,
            // A checked model stays listed after "show all" is folded.
            for (final h in hidden)
              if (all || checked.contains(h.spec)) h,
          ])
            _row(m),
          if (hidden.isNotEmpty) _showAll(models, hidden, all),
        ],
        filterable: true,
        fuzzy: true,
        multi: true,
        initial: at,
        initialFilter: filter,
        subtitle: [
          hint,
          _filteredNote(hidden, all),
        ].where((s) => s.isNotEmpty).join(' · '),
        header: _header,
        hint: l(
          'Space check · Enter done${hidden.isEmpty ? '' : ' · Ctrl+H ${all ? 'filter' : 'show all'}'} · Esc skip, search in /model later',
          'Space 勾选 · Enter 完成${hidden.isEmpty ? '' : ' · Ctrl+H ${all ? '收起' : '显示全部'}'} · Esc 跳过，以后在 /model 里搜索',
        ),
        actions: {if (hidden.isNotEmpty) 'ctrl+h': ':all'},
      )..checked.addAll(checked);
      final picked = await screen.choose(picker);
      if (picked == ':all') {
        all = !all;
        filter = picker.filter;
        checked
          ..clear()
          ..addAll(picker.checked);
        at = ':all';
        continue;
      }
      if (picked == null) return null;
      return picked.split('\n').where((s) => s.isNotEmpty).toList();
    }
  }

  List<String> get _header => [
    l('model', '模型'),
    l('context', '上下文'),
    l('price in/out', '价格 入/出'),
    '',
  ];

  Option _row(ModelEntry m) => Option(
    m.spec,
    m.spec,
    cells: [
      m.info.id,
      windowLabel(m.info.contextWindow),
      priceLabel(m.info),
      m.info.hidden != null
          ? hiddenReason(m.info, l)
          : m.source == 'manual'
          ? l('added by hand', '手动')
          : (m.info.name ?? ''),
    ],
  );

  /// The visible "show all" / "filter" row; Ctrl+H does the same where the
  /// terminal reports it.
  Option _showAll(
    List<ModelEntry> models,
    List<ModelEntry> hidden,
    bool all,
  ) => Option(
    all
        ? l(
            '▴ Filter again: hide ${hidden.length} (${hiddenReasons(hidden, l)})',
            '▴ 收起：隐藏 ${hidden.length} 个（${hiddenReasons(hidden, l)}）',
          )
        : l(
            '▾ Show all ${models.length + hidden.length}, including ${hiddenReasons(hidden, l)}',
            '▾ 显示全部 ${models.length + hidden.length} 个，含 ${hiddenReasons(hidden, l)}',
          ),
    ':all',
    command: true,
    divider: true,
  );

  String _filteredNote(List<ModelEntry> hidden, bool all) => hidden.isEmpty
      ? ''
      : all
      ? l(
          'showing all, including ${hiddenReasons(hidden, l)}',
          '显示全部，含 ${hiddenReasons(hidden, l)}',
        )
      : l(
          '${hidden.length} hidden: ${hiddenReasons(hidden, l)}',
          '已隐藏 ${hidden.length} 个：${hiddenReasons(hidden, l)}',
        );
}
