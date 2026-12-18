part of 'app.dart';

final _columns = Expando<(int, int)>();

extension _Blocks on _HarnessState {
  /// Consecutive tool rows share name and argument column widths.
  void alignTools() {
    final run = <ToolBlock>[];
    void close() {
      if (run.isEmpty) return;
      var name = 0, arg = 0;
      for (final b in run) {
        name = cells(b.name) > name ? cells(b.name) : name;
        arg = cells(b.arg) > arg ? cells(b.arg) : arg;
      }
      for (final b in run) {
        _columns[b] = (name, arg);
      }
      run.clear();
    }

    for (final b in ui.blocks) {
      if (b is ToolBlock) {
        run.add(b);
      } else {
        close();
      }
    }
    close();
  }

  Component spaced(int i, int width) {
    final b = ui.blocks[i];
    final previous = i == 0 ? null : ui.blocks[i - 1];
    final tight =
        i == 0 ||
        b.kind == BlockKind.usage ||
        b is ToolBlock && previous is ToolBlock ||
        b.kind == BlockKind.notice && previous?.kind == BlockKind.notice;
    final child = block(b, width);
    return tight
        ? child
        : Padding(padding: const EdgeInsets.only(top: 1), child: child);
  }

  TextSpan span(String text, {Color? color, bool bold = false, Color? bg}) =>
      TextSpan(
        text: text,
        style: palette.style(color: color, bold: bold, background: bg),
      );

  Component line(List<TextSpan> spans) =>
      RichText(text: TextSpan(children: spans));

  Component block(Block b, int width) {
    switch (b.kind) {
      case BlockKind.welcome:
        return welcomeCard(b as WelcomeBlock, width);
      case BlockKind.assistant:
        final text = ui.clean(b.text);
        if (text.trim().isEmpty) return const SizedBox();
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('● ', style: TextStyle(color: palette.amber)),
            Expanded(child: AssistantMarkdown(text, monochrome: monochrome)),
          ],
        );
      case BlockKind.user:
        final user = b is UserBlock ? b : null;
        final text = ui.clean(b.text);
        final extra = user == null || user.attachments == 0
            ? ''
            : ui.l(
                '  (+${user.attachments} terminal output)',
                '  （附带 ${user.attachments} 段终端输出）',
              );
        return Container(
          color: palette.userBar,
          child: RichText(
            text: TextSpan(
              children: [
                span('› ', color: palette.blue, bold: true),
                if (user?.label case final String label)
                  span('$label · ', color: palette.dim),
                span(text, color: palette.bright, bold: monochrome),
                span(extra, color: palette.dim),
              ],
            ),
          ),
        );
      case BlockKind.tool:
        return toolRow(b as ToolBlock, width);
      case BlockKind.diff:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: diffLines(ui.clean(b.text), expanded ? 1000 : 12, width),
        );
      case BlockKind.info:
        final lines = ui.clean(b.text).split('\n');
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(lines.first, style: palette.style(bold: true)),
            for (final l in lines.skip(1))
              Text('  $l', style: TextStyle(color: palette.dim)),
          ],
        );
      case BlockKind.notice:
        final text = ui.clean(b.text);
        final error = RegExp(r'^(error|Error|错误)\b|^error:').hasMatch(text);
        return Text(
          error ? '✗ $text' : text,
          style: TextStyle(color: error ? palette.red : palette.dim),
        );
      case BlockKind.usage:
        return Text(ui.clean(b.text), style: TextStyle(color: palette.dim));
      case BlockKind.interrupt:
        return line([
          span('■ ', color: palette.amber),
          span(ui.clean(b.text), color: palette.dim),
        ]);
      case BlockKind.failure:
        final f = b as FailureBlock;
        return Container(
          decoration: BoxDecoration(
            border: BoxBorder.all(
              color: f.resolved ? palette.border : (palette.red ?? Colors.red),
              style: BoxBorderStyle.rounded,
            ),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 1),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              line([
                span(
                  f.resolved ? '✓ ' : '✗ ',
                  color: f.resolved ? palette.green : palette.red,
                ),
                span(ui.clean(f.title), color: palette.red, bold: true),
              ]),
              Text(
                '  ${ui.clean(f.detail)}',
                style: TextStyle(color: palette.dim),
              ),
            ],
          ),
        );
      case BlockKind.compaction:
        final text = ' ${ui.clean(b.text)} · /status ';
        final side = ((width - cells(text)) / 2).floor().clamp(2, 200);
        return Text(
          '${'─' * side}$text${'─' * side}',
          style: TextStyle(color: palette.dim),
          maxLines: 2,
        );
    }
  }

  Component toolRow(ToolBlock b, int width) {
    final (nameMax, argMax) = _columns[b] ?? (cells(b.name), cells(b.arg));
    final nameW = nameMax.clamp(1, 16);
    final argW = argMax.clamp(1, (width - nameW - 30).clamp(12, 200));
    final running = b.state == ToolState.running;
    final markColor = switch (b.state) {
      ToolState.running => palette.amber,
      ToolState.ok => palette.green,
      ToolState.failed => palette.red,
    };
    final mark = running ? spinner : b.mark;
    final secondsRunning = DateTime.now().difference(b.started).inSeconds;
    final summary = running
        ? b.awaiting
              ? ui.l('awaiting approval', '等待确认')
              : (b.change.isNotEmpty ? b.change : '${secondsRunning}s')
        : b.summary;
    final rows = <Component>[
      line([
        span('$mark ', color: markColor),
        span(padCells(fitCells(b.name, nameW), nameW), color: palette.bright),
        span('  '),
        span(padCells(fitTail(b.arg, argW), argW)),
        span('  '),
        span(
          summary,
          color: b.state == ToolState.failed
              ? palette.red
              : b.awaiting
              ? palette.amber
              : palette.dim,
        ),
      ]),
    ];
    final indent = '  ⎿  ', more = '     ';
    var first = true;
    String lead() {
      final value = first ? indent : more;
      first = false;
      return value;
    }

    if (running && b.lastLine.isNotEmpty) {
      rows.add(
        Text(
          '${lead()}${fitCells(b.lastLine, width - 6)}',
          style: TextStyle(color: palette.faint),
          maxLines: 1,
        ),
      );
    }
    if (b.note != null) {
      rows.add(
        Text('${lead()}${b.note}', style: TextStyle(color: palette.dim)),
      );
    }
    final failed = b.state == ToolState.failed;
    if (b.output.isNotEmpty && (failed || expanded) && !running) {
      final shown = expanded
          ? b.output.take(400).toList()
          : b.output.sublist((b.output.length - 3).clamp(0, b.output.length));
      for (final o in shown) {
        rows.add(
          Text(
            '${lead()}${fitCells(o, width - 6)}',
            style: TextStyle(color: failed ? palette.body : palette.dim),
            maxLines: 1,
          ),
        );
      }
      final hidden = b.output.length - shown.length;
      if (hidden > 0)
        rows.add(
          Text(
            '$more${ui.l('… $hidden more lines · Ctrl+O to expand', '… 还有 $hidden 行 · Ctrl+O 展开')}',
            style: TextStyle(color: palette.faint),
          ),
        );
    }
    if (expanded && b.diff != null) {
      rows.addAll(diffLines(b.diff!, 1000, width, indent: 4));
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: rows);
  }

  /// Numbered diff lines; [limit] lines, then a "more" hint.
  List<Component> diffLines(
    String diff,
    int limit,
    int width, {
    int indent = 2,
    int offset = 0,
  }) {
    final lines = numberedDiff(diff);
    final digits = lines.any((l) => l.number != null)
        ? lines
              .map((l) => '${l.number ?? ''}'.length)
              .fold(2, (a, b) => a > b ? a : b)
        : 0;
    final out = <Component>[];
    final shown = lines.skip(offset).take(limit).toList();
    for (final d in shown) {
      final color = d.marker == '+'
          ? palette.green
          : d.marker == '-'
          ? palette.red
          : null;
      out.add(
        RichText(
          maxLines: 1,
          text: TextSpan(
            children: [
              span(
                '${' ' * indent}${digits == 0 ? '' : '${'${d.number ?? ''}'.padLeft(digits)} '}',
                color: palette.faint,
              ),
              span(
                fitCells(
                  '${d.marker == '⋯' ? '⋯' : d.marker} ${d.text}',
                  width - indent - digits - 2,
                ),
                color: color,
              ),
            ],
          ),
        ),
      );
    }
    final hidden = lines.length - offset - shown.length;
    if (hidden > 0)
      out.add(
        Text(
          '${' ' * indent}${ui.l('… $hidden more lines · Ctrl+O full diff', '… 还有 $hidden 行 · Ctrl+O 完整 diff')}',
          style: TextStyle(color: palette.faint),
        ),
      );
    return out;
  }

  Component welcomeCard(WelcomeBlock w, int width) {
    final l = ui.l;
    final owner = w.controller?.ownerStatus;
    final member = owner == null ? w.member : owner.member;
    final expert = owner?.expert ?? w.expert;
    final authorizationChanged =
        owner?.authorizationChanged ?? w.authorizationChanged;
    final mode = owner?.mode ?? w.permissionMode;
    final missingKey = owner?.missingKey ?? w.missingKey;
    final demo = !expert && w.demo;
    final compact = width + 2 < _compactTerminalWidth;
    final rows = <Component>[
      line([
        span('● ', color: palette.amber),
        span('harness', color: palette.bright, bold: true),
        span(' $harnessVersion', color: palette.dim),
        if (!compact)
          span(
            l(' · terminal coding agent', ' · 终端编程 Agent'),
            color: palette.dim,
          ),
      ]),
      if (!compact) Text(''),
    ];
    Component field(String key, List<TextSpan> value) =>
        line([span(padCells(key, 11), color: palette.dim), ...value]);
    rows.add(
      field('workspace', [
        span(
          fitTail(
            ui.clean(w.workspace),
            (width -
                    20 -
                    (compact || w.git == null ? 0 : cells(w.git!.branch) + 20))
                .clamp(16, 400),
          ),
        ),
        if (!compact && w.git != null) ...[
          span('   git ', color: palette.dim),
          span(ui.clean(w.git!.branch)),
          if (w.git!.changed > 0)
            span(
              l(' · ${w.git!.changed} changed', ' · ${w.git!.changed} 处改动'),
              color: palette.amber,
            ),
        ],
      ]),
    );
    if ((!compact || expert) && member != null) {
      rows.add(field('agent', [span(fitCells(member, width - 17))]));
    }
    final model = demo
        ? l('scripted (demo)', 'scripted（演示）')
        : ui.clean(owner?.model ?? w.model);
    rows.add(
      field('model', [
        span(compact ? fitCells(model, width - 17) : model),
        if (missingKey && !compact)
          span(l('   API key required', '   需要 API 密钥'), color: palette.red),
        if (member == null && !compact)
          span(l('   /model to switch', '   /model 切换'), color: palette.dim),
      ]),
    );
    if (!compact || expert)
      rows.add(
        field('mode', [
          span(mode, color: palette.permissionMode(mode)),
          if (!compact && !authorizationChanged)
            span(
              '  ${permissionModeSummary(mode, l)} · ${l('⇧Tab to change', '⇧Tab 切换')}',
              color: palette.dim,
            ),
        ]),
      );
    if (member == null && !compact)
      rows.add(
        field('context', [
          if (w.notes != null) ...[
            span(w.notes!.name),
            span(
              l(
                ' (${w.notes!.lines} lines) loaded',
                '（${w.notes!.lines} 行）已加载',
              ),
              color: palette.dim,
            ),
          ] else
            span(
              l('no AGENTS.md in this directory', '这个目录没有 AGENTS.md'),
              color: palette.dim,
            ),
        ]),
      );
    if (w.resumed)
      rows.add(
        field('session', [
          span(
            l('resumed · ${w.resumedTurns} turns', '已恢复 · ${w.resumedTurns} 轮'),
          ),
        ]),
      );
    final children = <Component>[
      Container(
        decoration: BoxDecoration(
          border: BoxBorder.all(
            color: palette.border,
            style: BoxBorderStyle.rounded,
          ),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: rows,
        ),
      ),
    ];
    // The live revocation already adds a transcript notice. Keep the
    // welcome advice for a session that opened with revoked authority.
    if (expert && authorizationChanged) {
      final notice = ui.clean(expertAuthorizationNotice);
      if (!ui.blocks.any(
        (block) => block.kind == BlockKind.notice && block.text == notice,
      )) {
        children.add(Text(notice, style: TextStyle(color: palette.amber)));
      }
    }
    if (missingKey) {
      children.add(
        Text(
          l(
            'Use /connect NAME to enter an API key for your connection.',
            '用 /connect NAME 为连接输入 API 密钥。',
          ),
          style: TextStyle(color: palette.amber),
        ),
      );
    }
    if (!w.resumed && (!compact || demo)) {
      children
        ..add(Text(''))
        ..add(
          Text(
            demo ? l('Try it', '试一试') : l('You could start with', '可以这样开始'),
            style: TextStyle(color: palette.dim),
          ),
        );
      final examples = demo
          ? [
              l('Type anything to begin', '输入任意内容开始'),
              l('Or type 1–4 to pick a flow directly', '或者直接输入 1–4 选择一段演示'),
            ]
          : [
              l(
                'How do I run this project? Get the tests passing',
                '这个项目怎么跑起来？帮我把测试跑通',
              ),
              l('Explain the structure and the main modules', '讲讲这个项目的结构和主要模块'),
              l(
                'Review my uncommitted changes for problems',
                '看看我还没提交的改动有没有问题',
              ),
            ];
      for (final e in examples) {
        children.add(line([span('  › ', color: palette.blue), span(e)]));
      }
    }
    if (w.recent.isNotEmpty) {
      final label = l('Recent sessions here', '这个目录的最近会话');
      final open = l('/resume to open', '/resume 打开');
      final whenW = w.recent
          .map((s) => cells(ago(s.updated, l)))
          .fold(0, (a, b) => a > b ? a : b);
      String activity(SessionSummary s) => l(
        '${s.turns} turn${s.turns == 1 ? '' : 's'} · ${s.files} file${s.files == 1 ? '' : 's'}${compact ? '' : ' changed'}',
        compact
            ? '${s.turns} 轮 · ${s.files} 文件'
            : '${s.turns} 轮 · ${s.files} 文件改动',
      );
      final activityW = w.recent
          .map((s) => cells(activity(s)))
          .reduce((a, b) => a > b ? a : b);
      final titleW = (width - whenW - activityW - 6).clamp(1, 34);
      final rowW = (whenW + titleW + activityW + 6).clamp(0, width);
      children
        ..add(Text(''))
        ..add(
          line([
            span(
              padCells(
                label,
                (rowW - cells(open)).clamp(cells(label) + 2, 200),
              ),
              color: palette.dim,
            ),
            span(open, color: palette.dim),
          ]),
        );
      for (final s in w.recent) {
        children.add(
          line([
            span(
              '  ${padCells(ago(s.updated, l), whenW)}  ',
              color: palette.dim,
            ),
            span(padCells(fitCells(ui.clean(s.title), titleW), titleW)),
            span(
              '  ${fitCells(activity(s), width - whenW - titleW - 6)}',
              color: palette.dim,
            ),
          ]),
        );
      }
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    );
  }
}
