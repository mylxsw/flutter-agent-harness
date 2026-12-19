part of 'app.dart';

extension _Panels on _HarnessState {
  /// Text spaced so [right] ends at the last column.
  List<TextSpan> spread(List<TextSpan> left, List<TextSpan> right, int width) {
    int w(List<TextSpan> s) => s.fold(0, (a, b) => a + cells(b.text ?? ''));
    final gap = width - w(left) - w(right);
    if (gap < 2) {
      // Keep the right-hand action; shorten the description instead.
      if (left.length > 1 && w(right) + w(left.take(1).toList()) + 2 <= width)
        return spread(left.take(1).toList(), right, width);
      return left;
    }
    return [...left, span(' ' * gap), ...right];
  }

  Component demoBanner(int width) {
    final l = ui.l;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 1),
      child: RichText(
        maxLines: 1,
        text: TextSpan(
          children: spread(
            [
              TextSpan(
                text: l(' DEMO ', ' 演示模式 '),
                style: TextStyle(
                  color: monochrome
                      ? null
                      : const Color.fromRGB(0x16, 0x19, 0x1F),
                  backgroundColor: palette.amber,
                  fontWeight: FontWeight.bold,
                  reverse: monochrome,
                ),
              ),
              span(
                l(
                  ' Pre-written replies · no model calls · no file changes',
                  ' 回复是预设剧本，不调用任何模型，也不会改动你的文件',
                ),
                color: palette.dim,
              ),
            ],
            [
              span(
                l(
                  'Connect a real model → harness init',
                  '连接真实模型 → harness init',
                ),
                color: palette.amber,
              ),
            ],
            width - 2,
          ),
        ),
      ),
    );
  }

  Component composerField() {
    final picker = ui.picker;
    final textInput = picker?.textInput == true;
    final controller = textInput ? answer : composer;
    final l = ui.l;
    final placeholder = textInput
        ? l('Type your answer…', '输入你的回答…')
        : busy
        ? ui.agent.active != null && !ui.agent.demo
              ? l('Enter to steer the current turn…', '按 Enter 引导当前轮…')
              : l(
                  'Keep typing; it is sent when this turn ends…',
                  '继续输入，本轮结束后发送…',
                )
        : pauseReason != null
        ? l(
            'Turn paused · Enter on empty input to continue',
            '本轮已暂停 · 空输入时按 Enter 继续',
          )
        : ui.agent.demo
        ? l('Type 1–4 to pick a demo, or anything else', '输入 1–4 选择演示，或者随便说点什么')
        : l('Describe a task or ask a question…', '描述要做的事，或者直接提问…');
    final extras = textInput || busy || pauseReason != null
        ? ''
        : l(
            '   @ file · / commands · ! shell',
            '   @ 引用文件 · / 命令 · ! 运行 shell',
          );
    final secret = textInput && picker!.secret;
    final input = TextField(
      key: ValueKey(textInput),
      controller: controller,
      focused: true,
      maxLines: secret ? 1 : 8,
      minLines: 1,
      obscureText: secret,
      showCursor: !monochrome,
      onKeyEvent: (event) =>
          identical(picker, ui.picker) ? key(event) : staleKey(event),
      onSubmitted: (value) {
        if (identical(picker, ui.picker)) unawaited(submit(value));
      },
      onChanged: (s) {
        final edit = ui.picker?.textInput == true ? answer : composer;
        // A draft can reach a new prompt before this field is rebuilt, so
        // ask the current prompt rather than the one the field was built for.
        final safe = ui.picker?.secret == true ? s : ui.clean(s);
        if (s != safe) edit.text = safe;
        paletteIndex = 0;
        refresh();
      },
      onPaste: (s) {
        if (!identical(picker, ui.picker)) return true;
        if (picker?.kind == PickerKind.approvalReason &&
            DateTime.now().isBefore(picker!.armed)) {
          return true;
        }
        final edit = picker?.textInput == true ? answer : composer;
        if (picker != null && !picker.textInput) {
          if (picker.filterable) {
            picker.filter = ui.clean(picker.filter + s);
            picker.selected = 0;
            picker.settle();
            refresh();
          }
          return true;
        }
        final start = edit.selection.start.clamp(0, edit.text.length);
        final end = edit.selection.end.clamp(start, edit.text.length);
        final text = edit.text.replaceRange(start, end, s);
        edit.text = secret ? text : ui.clean(text);
        refresh();
        return true;
      },
    );
    // Nocterm 0.9 caches placeholder text during layout. Paint the hint
    // independently so changing turn state preserves the active editor.
    return Stack(
      key: const ValueKey('composer'),
      children: [
        RichText(
          maxLines: 1,
          text: TextSpan(
            children: controller.text.isEmpty
                ? [
                    // The cursor occupies the first cell.
                    span(' $placeholder', color: palette.dim),
                    span(extras, color: palette.faint),
                  ]
                : [],
          ),
        ),
        input,
      ],
    );
  }

  Component inputBox() => Container(
    margin: const EdgeInsets.symmetric(horizontal: 1),
    decoration: BoxDecoration(
      border: BoxBorder.all(
        color: palette.border,
        style: BoxBorderStyle.rounded,
      ),
    ),
    padding: const EdgeInsets.symmetric(horizontal: 1),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('› ', style: palette.style(color: palette.blue, bold: true)),
        Expanded(child: composerField()),
      ],
    ),
  );

  Component queuedLine(int width) {
    final l = ui.l;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: RichText(
        maxLines: 1,
        text: TextSpan(
          children: [
            span('↳ ${l('Queued: ', '已排队：')}', color: palette.dim),
            span(
              '“${fitCells(queued.replaceAll('\n', ' '), (width - 50).clamp(10, 80))}”',
              color: palette.bright,
            ),
            span(
              l(
                ' sent when this turn ends · ↑ edit · Ctrl+U withdraw',
                ' 本轮结束后发送 · ↑ 编辑 · Ctrl+U 撤回',
              ),
              color: palette.dim,
            ),
          ],
        ),
      ),
    );
  }

  /// What is happening right now, directly above the input.
  Component? progressLine(int width) {
    final l = ui.l;
    final picker = ui.picker;
    if (picker != null && !picker.textInput) return null;
    String? activity;
    final agent = ui.agent;
    if (agent.active != null) {
      final running = ui.tools.values
          .where((b) => b.state == ToolState.running)
          .lastOrNull;
      activity = picker?.textInput == true
          ? l('Waiting for your answer', '等你回答')
          : running != null
          ? l('Running ${running.name}', '运行 ${running.name}')
          : ui.partial != null
          ? l('Replying', '正在回复')
          : l('Thinking', '正在思考');
    } else if (demo.running) {
      activity = demo.activity.isEmpty ? l('Replying', '正在回复') : demo.activity;
    } else if (shell != null) {
      activity = l('Running shell command', '运行 shell 命令');
    } else if (busy) {
      activity = l('Working', '处理中');
    }
    if (hint.isNotEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 1),
        child: Text(hint, style: TextStyle(color: palette.amber)),
      );
    }
    if (activity == null) {
      if (pauseReason == null) return null;
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 1),
        child: Text(
          l(
            'Paused: ${pauseLabel(pauseReason!, l)} · Enter on empty input to continue',
            '已暂停：${pauseLabel(pauseReason!, l)} · 空输入时按 Enter 继续',
          ),
          style: TextStyle(color: palette.amber),
        ),
      );
    }
    final run = agent.rows
        .where((r) => r['type'] == 'runStarted')
        .lastOrNull?['runId'];
    final down = agent.active != null && run is String
        ? agent.usage(run).$2
        : 0;
    final cancelling = agent.active?.cancelled == true;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 1),
      child: RichText(
        maxLines: 1,
        text: TextSpan(
          children: [
            span('$spinner ', color: palette.amber),
            span(activity, color: palette.bright),
            span(
              ' · ${seconds(elapsed.elapsed).replaceAll(RegExp(r'\.\ds$'), 's')}',
              color: palette.dim,
            ),
            if (down > 0)
              span(' · ↓ ${compactCount(down)} tok', color: palette.dim),
            span(
              cancelling
                  ? l(' · interrupting…', ' · 正在中断…')
                  : l(' · Esc to interrupt', ' · Esc 中断'),
              color: palette.dim,
            ),
          ],
        ),
      ),
    );
  }

  Component statusBar(int width) {
    final l = ui.l;
    final agent = ui.agent;
    Component footer(List<TextSpan> spans) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 1),
      child: RichText(maxLines: 1, text: TextSpan(children: spans)),
    );
    if (agent.memberRevoked) {
      return footer([
        span('Agent revoked · /agents to reselect', color: palette.amber),
      ]);
    }
    final owner = agent.ownerStatus;
    final permissionMode = owner.mode;
    final member = owner.member;
    if (owner.expert && owner.authorizationChanged) {
      return footer([
        span(fitCells(member!, (width - 37).clamp(3, 18)), color: palette.dim),
        span(' revoked /return /resolve-expert', color: palette.amber),
      ]);
    }
    final compact = width < _compactTerminalWidth;
    final approving = ui.picker?.kind == PickerKind.approval;
    final fullDecision = l('waiting for your decision', '等待你的决定');
    final decision = compact && fullDecision == 'waiting for your decision'
        ? (cells(permissionMode) > 12 ? 'Approval' : 'Approval pending')
        : fullDecision;
    final mode = span(
      permissionMode,
      color: palette.permissionMode(permissionMode),
      bold: permissionMode == 'bypassPermissions',
    );
    final memberWidth =
        (width -
                cells(permissionMode) -
                8 -
                (approving ? cells(decision) + 2 : 0))
            .clamp(0, compact ? 16 : width);
    final left = <TextSpan>[
      if (member != null && memberWidth > 1)
        span('${fitCells(member, memberWidth)}  ', color: palette.dim),
      span('● ', color: palette.permissionMode(permissionMode)),
      mode,
      if (!compact && !approving && !agent.sandboxAvailable)
        span(l('  no sandbox', '  无沙箱'), color: palette.dim),
      if (!approving)
        span(owner.expert ? ' /return' : ' ⇧Tab', color: palette.faint),
    ];
    final lastContext = contextAttempt?.context;
    final window = (owner.settings?['contextWindow'] as int?) ?? 128000;
    final model = usageModel(owner.settings);
    final context =
        contextAttempt?.model == model && lastContext?.window == window
        ? lastContext
        : null;
    final percent = context?.percent;
    final contextLabel = percent == null
        ? null
        : 'ctx ${context!.method == 'heuristic' ? '~' : ''}${percent == 0 && context.tokens > 0 ? '<1' : percent}%';
    final tokens = totals.tokens;
    final cost = totals.estimatedCost((
      model: model,
      prices: owner.settings?['prices'],
    ), symbol: true);
    final right = <TextSpan>[];
    if (approving) {
      right.add(span(decision, color: palette.amber));
    } else if (ui.flash != null) {
      right.add(span(ui.flash!, color: palette.amber));
    } else if (agent.setupPending) {
      right.add(span(l('no model configured', '未配置模型'), color: palette.amber));
    } else if (owner.missingKey) {
      right.add(span('API key required', color: palette.amber));
    } else if (agent.demo && !owner.expert) {
      right.add(
        span(
          l('scripted · demo · free', 'scripted · 演示 · 不计费'),
          color: palette.dim,
        ),
      );
    } else if (percent != null && percent >= 80) {
      final filled = (percent / 10).floor().clamp(0, 10);
      right
        ..add(span('$contextLabel ', color: palette.amber))
        ..add(
          span(
            monochrome
                ? '[${'#' * filled}${'.' * (10 - filled)}]'
                : '${'█' * filled}${'░' * (10 - filled)}',
            color: palette.amber,
          ),
        )
        ..add(
          span(
            l(' · near the limit; will compact', ' · 接近上限，将自动压缩'),
            color: palette.amber,
          ),
        );
    } else {
      for (final field in [
        if (owner.expert || tokens != null) owner.model,
        if (contextLabel != null) contextLabel,
        if (tokens case final int count)
          '${totals.complete ? '' : '≥'}${compactCount(count)} tok',
        if (cost != null) l('$cost est.', '$cost 估算'),
        if (tokens == null) l('? for keys', '? 快捷键'),
      ]) {
        right.add(span(field, color: palette.dim));
      }
    }
    final used = left.fold(0, (sum, item) => sum + cells(item.text ?? ''));
    final available = width - 4 - used;
    final trailing = <TextSpan>[];
    var remaining = available;
    for (final item in right) {
      final value = item.text ?? '';
      final separator =
          trailing.isEmpty || percent != null && percent >= 80 && !approving
          ? ''
          : ' · ';
      final required = cells(separator) + cells(value);
      if (required > remaining) continue;
      trailing.add(TextSpan(text: '$separator$value', style: item.style));
      remaining -= required;
    }
    return footer(trailing.isEmpty ? left : spread(left, trailing, width - 2));
  }

  List<Component> completions(int width) {
    final l = ui.l;
    final commands = matches;
    final paths = commands.isEmpty ? fileMatches : const <String>[];
    final items = commands.isNotEmpty ? commands : paths;
    if (items.isEmpty) return [];
    final selected = paletteIndex % items.length;
    final start = (selected - 6).clamp(0, items.length);
    final shown = items.skip(start).take(7).toList();
    final typed = commands.isNotEmpty ? composer.text : (mention ?? '');
    final rows = <Component>[];
    for (final (i, item) in shown.indexed) {
      final active = start + i == selected;
      final label = commands.isNotEmpty ? item : '@$item';
      final lower = label.toLowerCase();
      // Lower-casing can change length (İ); only highlight when it did not.
      final at = lower.length == label.length
          ? lower.indexOf(typed.toLowerCase())
          : -1;
      final hit = typed.isEmpty || at < 0 || at + typed.length > label.length
          ? <TextSpan>[span(label, bold: active, color: palette.bright)]
          : [
              span(label.substring(0, at), color: palette.bright, bold: active),
              span(
                label.substring(at, at + typed.length),
                color: palette.amber,
                bold: true,
              ),
              span(
                label.substring(at + typed.length),
                color: palette.bright,
                bold: active,
              ),
            ];
      rows.add(
        RichText(
          maxLines: 1,
          text: TextSpan(
            children: [
              span(active ? '❯ ' : '  ', color: palette.amber),
              ...hit,
              if (commands.isNotEmpty) ...[
                span(' ' * (10 - cells(label)).clamp(1, 10)),
                span(slashHelp(item, l), color: palette.dim),
              ],
            ],
          ),
        ),
      );
    }
    final rest = items.length - shown.length;
    rows.add(
      Text(
        rest > 0
            ? l('  … $rest more · Tab completes', '  … 还有 $rest 个 · Tab 补全')
            : l('  Tab completes · Enter chooses', '  Tab 补全 · Enter 选择'),
        style: TextStyle(color: palette.faint),
      ),
    );
    return [
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 1),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: rows,
        ),
      ),
    ];
  }

  Component pickerPanel(Picker picker, int width, int height) {
    if (picker.kind == PickerKind.approval) {
      return approvalPanel(picker, width, height);
    }
    final l = ui.l;
    final title = ui.clean(picker.title);
    final subtitle = ui.clean(picker.subtitle);
    final inlineSubtitle = cells(title) + cells(subtitle) + 4 <= width;
    final rows = <Component>[
      line([
        span('◆ ', color: palette.amber),
        span(title, color: palette.bright, bold: true),
        if (inlineSubtitle && subtitle.isNotEmpty)
          span('  $subtitle', color: palette.dim),
      ]),
      if (!inlineSubtitle && subtitle.isNotEmpty)
        Text('  $subtitle', style: TextStyle(color: palette.dim)),
    ];
    if (picker.kind == PickerKind.help) {
      final lines = picker.wrapDetail
          ? wrapCells(picker.detail, width > 2 ? width - 2 : 1)
          : picker.detail.split('\n');
      picker.detailLineCount = lines.length;
      final offset = picker.detailOffset.clamp(0, lines.length - 1);
      for (final d in lines.skip(offset).take(18)) {
        rows.add(Text('  $d', style: TextStyle(color: palette.body)));
      }
      rows.add(
        Text('  ${picker.hint}', style: TextStyle(color: palette.faint)),
      );
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: rows,
      );
    }
    if (picker.filterable) {
      rows.add(
        line([
          span(l('  filter ', '  筛选 '), color: palette.dim),
          span(ui.clean(picker.filter), color: palette.bright),
          span('▏', color: palette.amber),
        ]),
      );
    }
    final options = picker.options;
    final numbered =
        picker.kind == PickerKind.question || picker.kind == PickerKind.confirm;
    // Column widths over every row, so filtering keeps the table steady.
    final widths = <int>[];
    for (final row in [picker.header, ...picker.entries.map((o) => o.cells)]) {
      for (final (i, c) in row.indexed) {
        // The last cell of a row is not padded, so it never sets a width.
        final w = i == row.length - 1 ? 0 : cells(ui.clean(c));
        if (widths.length <= i) {
          widths.add(w);
        } else if (w > widths[i]) {
          widths[i] = w;
        }
      }
    }
    String table(List<String> row) => [
      for (final (i, c) in row.indexed)
        i == row.length - 1 ? ui.clean(c) : padCells(ui.clean(c), widths[i]),
    ].join('   ');
    if (picker.header.isNotEmpty) {
      rows.add(
        Text(
          '    ${table(picker.header)}',
          style: TextStyle(color: palette.faint),
          maxLines: 1,
        ),
      );
    }
    final start = (picker.selected - 7).clamp(0, options.length);
    for (final (i, o) in options.indexed.skip(start).take(8)) {
      final active = i == picker.selected;
      if (o.divider) {
        rows.add(
          Text(
            '    ${'─' * (width - 6).clamp(4, 72)}',
            style: TextStyle(color: palette.faint),
          ),
        );
      }
      if (o.heading) {
        rows.add(
          Text(
            '  ${fitCells(ui.clean(o.label), width - 4)}',
            style: TextStyle(color: palette.dim),
            maxLines: 1,
          ),
        );
        continue;
      }
      if (o.group) {
        // A group title the highlight can rest on, to open its settings.
        rows.add(
          RichText(
            maxLines: 1,
            text: TextSpan(
              children: [
                span(active ? '❯ ' : '  ', color: palette.amber, bold: true),
                span(
                  fitCells(ui.clean(o.label), width - 4),
                  color: active ? palette.bright : palette.dim,
                  bold: active,
                ),
              ],
            ),
          ),
        );
        continue;
      }
      var label = o.cells.isEmpty ? ui.clean(o.label) : table(o.cells);
      if (picker.multi && !o.command)
        label = '${picker.checked.contains(o.value) ? '☑' : '☐'} $label';
      if (picker.multi && o.command) label = '  $label';
      rows.add(
        RichText(
          maxLines: 1,
          text: TextSpan(
            children: [
              span(active ? '❯ ' : '  ', color: palette.amber, bold: true),
              if (numbered && o.key != null)
                span('${o.key}  ', color: palette.dim),
              if (!numbered) span('  '),
              span(
                fitCells(label, width - 6),
                color: !o.enabled
                    ? palette.faint
                    : active
                    ? palette.bright
                    : palette.body,
                bold: active,
              ),
            ],
          ),
        ),
      );
    }
    if (options.length > start + 8) {
      rows.add(
        Text(
          l(
            '    … ${options.length - start - 8} more',
            '    … 还有 ${options.length - start - 8} 个',
          ),
          style: TextStyle(color: palette.faint),
        ),
      );
    }
    if (picker.detail.isNotEmpty) {
      rows.add(
        Text(
          '    ${ui.clean(picker.detail)}',
          style: TextStyle(color: palette.dim),
        ),
      );
    }
    final selected = options.elementAtOrNull(picker.selected);
    if (picker.kind == PickerKind.tasks && selected?.key == 'x') {
      rows.add(
        GestureDetector(
          onTap: () => ui.resolve('cancel ${selected!.value}'),
          behavior: HitTestBehavior.opaque,
          child: Text(
            l('  [x] Cancel task', '  [x] 取消任务'),
            style: TextStyle(color: palette.amber),
          ),
        ),
      );
    }
    if (picker.preview != null && selected != null) {
      final steps = picker.preview!(selected);
      if (steps.isNotEmpty) {
        rows
          ..add(Text(''))
          ..add(
            Text(
              l(
                '  Preview · last ${steps.length} steps',
                '  预览 · 最后 ${steps.length} 步',
              ),
              style: TextStyle(color: palette.dim),
            ),
          );
        final textW = steps
            .map((s) => cells(s.$2))
            .fold(0, (a, b) => a > b ? a : b)
            .clamp(0, (width - 30).clamp(10, 60));
        for (final (mark, text, summary) in steps) {
          rows.add(
            RichText(
              maxLines: 1,
              text: TextSpan(
                children: [
                  span(
                    '  $mark ',
                    color: switch (mark) {
                      '›' => palette.blue,
                      '●' => palette.amber,
                      '✓' => palette.green,
                      _ => palette.red,
                    },
                  ),
                  span(
                    summary.isEmpty
                        ? fitCells(text, width - 6)
                        : padCells(fitCells(text, textW), textW),
                  ),
                  if (summary.isNotEmpty)
                    span('  $summary', color: palette.dim),
                ],
              ),
            ),
          );
        }
      }
    }
    final hint = picker.hint.isNotEmpty
        ? picker.hint
        : switch (picker.kind) {
            PickerKind.question => l(
              '↑↓ select · 1–${options.length} choose · Esc later',
              '↑↓ 选择 · 1–${options.length} 直接确认 · Esc 稍后回答',
            ),
            PickerKind.rules => l(
              '↑↓ select · r revoke · Esc close',
              '↑↓ 选择 · r 撤销 · Esc 关闭',
            ),
            _ => l(
              '↑↓ select · Enter confirm · Esc close',
              '↑↓ 选择 · Enter 确认 · Esc 关闭',
            ),
          };
    final count = picker.multi
        ? l(
            ' · ${picker.checked.length} checked',
            ' · 已选 ${picker.checked.length} 个',
          )
        : '';
    rows.add(Text('  $hint$count', style: TextStyle(color: palette.faint)));
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: rows,
    );
  }

  Component approvalPanel(Picker picker, int width, int height) {
    final l = ui.l;
    final e = picker.request ?? {};
    final name = ui.clean('${e['name'] ?? ''}');
    final resource = ui.clean(resourceLabel(e['resource'] ?? {}));
    final diff = picker.detail;
    final rows = <Component>[
      line([
        span('◆ ', color: palette.amber, bold: true),
        span(name, color: palette.bright, bold: true),
        if (e['name'] != 'run_command') ...[
          span('  '),
          span(fitTail(resource, width - cells(name) - 6)),
        ],
      ]),
    ];
    final remaining = (e['remainingEditPaths'] as List? ?? []).cast<String>();
    if (remaining.isNotEmpty) {
      final count = remaining.length;
      rows.add(
        Text(
          '  ${fitCells(l('Other proposed files ($count)', '其他提议文件（$count）'), width - 2)}',
          style: palette.style(color: palette.dim),
        ),
      );
      final limit = (height - 13).clamp(1, 3);
      for (final path in remaining.take(limit)) {
        rows.add(
          Text(
            '    ${fitTail(ui.clean(path).replaceAll('\n', ' '), width - 5)}',
          ),
        );
      }
      if (count > limit) {
        rows.add(
          Text(l('    +${count - limit} more', '    另有 ${count - limit} 个文件')),
        );
      }
    }
    if (diff.isNotEmpty) {
      final (a, r, hunks) = diffStats(diff);
      rows.add(
        line([
          span('  '),
          span('+$a', color: palette.green),
          span(' '),
          span('−$r', color: palette.red),
          span(
            l('  $hunks hunk${hunks == 1 ? '' : 's'}', '  $hunks 处'),
            color: palette.dim,
          ),
        ]),
      );
      rows.addAll(
        diffLines(
          diff,
          // Keep the decision keys visible below the diff.
          (height - rows.length - picker.options.length - 4).clamp(
            0,
            picker.showDetail ? 20 : 12,
          ),
          width,
          indent: 4,
          offset: picker.showDetail ? picker.detailOffset : 0,
        ),
      );
    } else if (e['name'] == 'run_command') {
      rows.add(
        line([
          span('    \$ ', color: palette.dim),
          span(resource, color: palette.bright, bold: true),
        ]),
      );
    }
    if (e['resource'] case final Map shell when e['name'] == 'run_shell') {
      if (shell['network'] == true) {
        rows.add(Text(l('  Network access requested', '  请求联网')));
      }
      if (shell['outsideWorkspace'] == true) {
        rows.add(
          Text(
            l('  Working directory is outside the workspace', '  工作目录位于工作区外'),
          ),
        );
      }
    }
    final arguments = mcpApprovalPreview(
      e,
      ui.agent.redactApprovalValue,
      knownScalar: ui.agent.isApprovalCredentialScalar,
      maxLines: (height - rows.length - picker.options.length - 5).clamp(1, 10),
      width: width - 4,
    );
    if (arguments != null) {
      final heading = e['name'] == 'mcp_discover'
          ? l('Process launch', '进程启动')
          : l('Invocation arguments', '调用参数');
      rows.add(Text('  $heading'));
      for (final row in arguments) {
        rows.add(Text('    ${fitCells(row, width - 4)}'));
      }
    }
    final question = switch (e['name']) {
      'edit_file' ||
      'write_file' => l('Allow changing $resource?', '允许修改 $resource？'),
      'delete_file' => l('Allow deleting $resource?', '允许删除 $resource？'),
      'run_command' ||
      'run_shell' => l('Allow running this command?', '允许运行这个命令？'),
      _ => l('Allow $name on $resource?', '允许 $name 访问 $resource？'),
    };
    rows
      ..add(Text(''))
      ..add(
        Text(
          '  ${fitCells(question, width - 4)}',
          style: palette.style(bold: true),
        ),
      );
    final armed = !DateTime.now().isBefore(picker.armed);
    final digits = [
      for (final o in picker.options)
        if (int.tryParse(o.key ?? '') != null) o.key!,
    ];
    final keys =
        digits.length > 1 &&
            int.parse(digits.last) - int.parse(digits.first) ==
                digits.length - 1
        ? '${digits.first}–${digits.last}'
        : digits.join('/');
    for (final (i, o) in picker.options.indexed) {
      final active = i == picker.selected;
      rows.add(
        RichText(
          maxLines: 1,
          text: TextSpan(
            children: [
              span(active ? '  ❯ ' : '    ', color: palette.amber, bold: true),
              span('${o.key}  ', color: palette.dim),
              span(
                fitCells(
                  width < 60
                      ? switch (o.value) {
                          'once' => l('Allow once', '允许一次'),
                          'session' => l('Allow this session', '本会话允许'),
                          _ => l('Deny…', '拒绝…'),
                        }
                      : ui.clean(o.label),
                  width - 10,
                ),
                color: !armed
                    ? palette.dim
                    : active
                    ? palette.bright
                    : palette.body,
                bold: active,
              ),
            ],
          ),
        ),
      );
    }
    final keysHint = picker.showDetail
        ? l('↑↓ scroll diff · Esc back', '↑↓ 滚动 diff · Esc 返回')
        : width < 60
        ? l(
            '$keys choose · Ctrl+O diff · Esc deny',
            '$keys 确认 · Ctrl+O 差异 · Esc 拒绝',
          )
        : l(
            '↑↓ select · $keys choose${diff.isEmpty ? '' : ' · Ctrl+O full diff'} · e open in \$EDITOR · Esc deny',
            '↑↓ 选择 · $keys 直接确认${diff.isEmpty ? '' : ' · Ctrl+O 完整 diff'} · e 用 \$EDITOR 打开 · Esc 拒绝',
          );
    rows.add(
      Text(
        '  ${fitCells(keysHint, width - 2)}',
        style: TextStyle(color: palette.faint),
      ),
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: rows,
    );
  }
}
