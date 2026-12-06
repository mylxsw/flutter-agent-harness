import 'dart:convert';
import 'package:flutter_agent_harness/policy_host.dart';
import 'package:flutter_agent_harness/questions.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'conversation.dart';
import 'l10n.dart';
import 'providers.dart';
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
      case '/model' || '/provider':
        if (message == '/model') {
          title = l('Switch model', '切换模型');
          subtitle = l(
            'applies from the next message; this conversation is kept',
            '从下一条消息起生效，当前对话保留',
          );
          hint = l(
            'Enter switch · Tab make default · Esc cancel',
            'Enter 切换 · Tab 设为默认 · Esc 取消',
          );
          header = [
            l('profile', 'profile'),
            l('provider / model', 'provider / model'),
            l('context', 'context'),
            l('credential', '凭证'),
          ];
          final profiles = agent.config.profiles;
          final covered = <String>{};
          for (final name in profiles.keys) {
            final meta = agent.config.displayProfile(profiles[name]);
            covered.add('${meta['provider']}/${meta['model']}');
            options.add(modelRow(name, meta, profiles[name], profile: name));
          }
          for (final name in providers.keys) {
            final meta = agent.config.displayProfile({'provider': name});
            final key = '${meta['provider']}/${meta['model']}';
            if (covered.contains(key) || meta['apiKeySet'] != true) continue;
            options.add(modelRow(name, meta, {}, spec: key));
          }
          options.add(
            Option(
              'scripted',
              '/model scripted',
              cells: [
                '${agent.demo ? '● ' : '  '}scripted',
                l(
                  'built-in demo · calls no API, for trying the flow and tests',
                  '内置演示模型 · 不调用任何 API，只用于体验流程和测试',
                ),
              ],
              divider: true,
            ),
          );
        } else {
          title = l('Switch provider', '切换服务商');
          for (final name in providers.keys) {
            final meta = agent.config.displayProfile({'provider': name});
            final enabled = meta['apiKeySet'] == true;
            options.add(
              Option(
                name,
                '/provider $name',
                enabled: enabled,
                cells: [
                  "${agent.profile['provider'] == name ? '● ' : '  '}$name",
                  '${meta['model']}',
                  "${meta['apiKeyEnv']} ${enabled ? '✓' : l('not set', '未设置')}",
                ],
              ),
            );
          }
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
        await agent.slash(message);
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
    if (selected.startsWith('default ')) {
      final name = selected.substring(8);
      agent.config.data['defaultProfile'] = name;
      agent.config.save();
      notice(l('Default profile: $name.', '默认模型已设为 $name。'));
      return;
    }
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
    if (selected.startsWith('/model ') || selected.startsWith('/provider ')) {
      final words = selected.split(' ');
      if (words.first == '/model') {
        agent.select(words[1]);
      } else {
        await agent.slash(selected);
        return;
      }
      notice(
        l(
          'Model: ${agent.demo ? 'scripted (demo)' : agent.modelName}. Applies from the next message.',
          '模型：${agent.demo ? 'scripted（演示）' : agent.modelName}，从下一条消息起生效。',
        ),
      );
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

  Option modelRow(
    String name,
    Json meta,
    Json stored, {
    String? profile,
    String? spec,
  }) {
    final enabled = meta['apiKeySet'] == true;
    final active = profile != null
        ? agent.profile['profile'] == profile
        : agent.profile['profile'] == null && agent.modelName == spec;
    final window = stored['contextWindow'] ?? 128000;
    return Option(
      name,
      '/model ${profile ?? spec}',
      enabled: enabled,
      data: profile,
      cells: [
        '${active ? '● ' : '  '}${profile ?? name}',
        '${meta['provider']} / ${meta['model']}',
        compactCount(window as int),
        "${meta['apiKeyEnv']} ${enabled ? '✓' : l('not set', '未设置')}",
      ],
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
