part of 'app.dart';

extension _Keyboard on _HarnessState {
  bool key(KeyboardEvent e) {
    final k = e.logicalKey, picker = ui.picker;
    if (e.matches(LogicalKey.keyC, ctrl: true)) {
      if (ui.agent.memberRevoked &&
          picker == null &&
          composer.text.isNotEmpty) {
        composer.clear();
        hint = '';
        refresh();
        return true;
      }
      final active = ui.agent.interruptibleTurn;
      if (active != null && active.cancelled) {
        component.exitApp(130);
        return true;
      }
      if (active != null || demo.running || shell != null) {
        if (queued.isNotEmpty) {
          composer.text = queued;
          queued = '';
        }
        interrupt();
        hint = ui.l('Interrupting…', '正在中断…');
      } else if (picker != null) {
        ui.resolve(null);
      } else if (composer.text.isNotEmpty) {
        composer.clear();
        hint = '';
      } else if (idleInterrupt != null &&
          DateTime.now().difference(idleInterrupt!) <
              const Duration(seconds: 2)) {
        component.exitApp(0);
      } else {
        idleInterrupt = DateTime.now();
        hint = ui.l('Press Ctrl+C again to exit', '再按一次 Ctrl+C 退出（会话已自动保存）');
      }
      refresh();
      return true;
    }
    idleInterrupt = null;
    if (hint.isNotEmpty && !busy) hint = '';
    if (e.matches(LogicalKey.keyO, ctrl: true)) {
      if (picker?.kind == PickerKind.approval) {
        picker!.showDetail = !picker.showDetail;
        picker.detailOffset = 0;
      } else {
        expanded = !expanded;
      }
      refresh();
      return true;
    }
    if (picker == null &&
        e.matches(LogicalKey.keyU, ctrl: true) &&
        composer.text.isEmpty) {
      queued = '';
      hint = '';
      refresh();
      return true;
    }
    if (picker != null) return pickerKey(e, picker);
    if (busy && k == LogicalKey.enter && e.isAltPressed) {
      unawaited(submit(composer.text, followUp: true));
      return true;
    }
    if (k == LogicalKey.tab && e.isShiftPressed) {
      cyclePermissionMode();
      return true;
    }
    if (k == LogicalKey.escape) {
      // Esc always stops the turn. A queued message goes back into the
      // composer rather than being lost, as with Ctrl+C.
      if (interrupt()) {
        if (queued.isNotEmpty && composer.text.isEmpty) {
          composer.text = queued;
          queued = '';
        }
      } else if (matches.isNotEmpty || mention != null) {
        composer.clear();
      }
      refresh();
      return true;
    }
    if (e.matches(LogicalKey.keyD, ctrl: true) &&
        composer.text.isEmpty &&
        !busy) {
      component.exitApp(0);
      return true;
    }
    if (e.matches(LogicalKey.keyR, ctrl: true)) {
      if (ui.agent.memberAuthorized) unawaited(searchHistory());
      return true;
    }
    if (e.matches(LogicalKey.keyP, ctrl: true)) {
      try {
        ui.cycleFavorite(e.isShiftPressed ? -1 : 1);
      } on FormatException catch (error) {
        ui.notice(error.message);
      }
      refresh();
      return true;
    }
    if (composer.text.isEmpty &&
        !busy &&
        (e.character == '?' || e.character == '？')) {
      unawaited(submit('?'));
      return true;
    }
    if (k == LogicalKey.pageUp || k == LogicalKey.pageDown) {
      scroll.scrollBy(
        k == LogicalKey.pageUp
            ? -scroll.viewportDimension
            : scroll.viewportDimension,
      );
      refresh();
      return true;
    }
    if (k == LogicalKey.end) {
      scroll.scrollToBottom();
      refresh();
      return true;
    }
    final options = matches;
    final paths = options.isEmpty ? fileMatches : const <String>[];
    if (options.isNotEmpty || paths.isNotEmpty) {
      final items = options.isNotEmpty ? options : paths;
      final current = items[paletteIndex % items.length];
      if (k == LogicalKey.tab) {
        if (options.isNotEmpty) {
          composer.text = '$current ';
        } else {
          complete(current);
        }
        refresh();
        return true;
      }
      if (k == LogicalKey.arrowDown || k == LogicalKey.arrowUp) {
        paletteIndex =
            (paletteIndex + (k == LogicalKey.arrowDown ? 1 : -1)) %
            items.length;
        refresh();
        return true;
      }
      if (k == LogicalKey.enter && !e.modifiers.hasAnyModifier) {
        if (options.isNotEmpty && !slashUsage.containsKey(composer.text)) {
          unawaited(submit(current));
          return true;
        }
        if (paths.isNotEmpty && mention != current) {
          complete(current);
          return true;
        }
      }
    }
    if (k == LogicalKey.arrowUp && queued.isNotEmpty && composer.text.isEmpty) {
      composer.text = queued;
      queued = '';
      refresh();
      return true;
    }
    if ((k == LogicalKey.arrowUp || k == LogicalKey.arrowDown) &&
        !composer.text.contains('\n') &&
        history.isNotEmpty &&
        ui.agent.memberAuthorized) {
      if (historyIndex == history.length) historyDraft = composer.text;
      historyIndex = (historyIndex + (k == LogicalKey.arrowUp ? -1 : 1)).clamp(
        0,
        history.length,
      );
      composer.text = historyIndex == history.length
          ? historyDraft
          : history[historyIndex];
      refresh();
      return true;
    }
    if (k == LogicalKey.enter &&
        !e.modifiers.hasAnyModifier &&
        composer.text.endsWith('\\')) {
      composer.text =
          composer.text.substring(0, composer.text.length - 1) + '\n';
      refresh();
      return true;
    }
    return false;
  }

  bool inlinePickerKey(KeyboardEvent event, Picker rendered) {
    if (!identical(rendered, ui.picker) && ui.picker != null) {
      return staleKey(event);
    }
    if (!rendered.releaseInputOnAnswer ||
        !rendered.answer.isCompleted ||
        ui.picker != null) {
      return key(event);
    }
    // The old panel can keep focus until the next frame.
    return staleKey(event);
  }

  /// A key meant for whatever follows the field or panel that received it:
  /// one painted before the current prompt, or one already answered. Typed
  /// text is kept as a draft of the next text prompt or composer. It never
  /// confirms, cancels or picks anything, so a fresh Enter submits it.
  bool staleKey(KeyboardEvent event) {
    // Nocterm also represents an input burst as an internal paste event.
    final text = event.matches(LogicalKey.keyV, ctrl: true)
        ? ClipboardManager.paste()
        : !event.isControlPressed && !event.isAltPressed && !event.isMetaPressed
        ? event.character
        : null;
    if (text == null ||
        !text.runes.every((rune) => rune >= 0x20 && rune != 0x7f)) {
      return true;
    }
    // An answered prompt stays on top until its future runs, so what follows
    // it is only known afterwards. This happens when Enter and the next keys
    // arrive in one read.
    // Text that arrives while some is still waiting queues behind it.
    if (ui.picker?.answer.isCompleted == true || deferredDraft.isNotEmpty) {
      if (deferredDraft.isEmpty) {
        Timer.run(() {
          final waiting = deferredDraft;
          deferredDraft = '';
          if (mounted) keepDraft(waiting);
        });
      }
      deferredDraft += text;
    } else {
      keepDraft(text);
    }
    return true;
  }

  void keepDraft(String text) {
    final picker = ui.picker;
    if (picker != null &&
        (!picker.textInput ||
            picker.answer.isCompleted ||
            DateTime.now().isBefore(picker.armed))) {
      return;
    }
    final draft = picker == null ? composer : answer;
    final next = draft.text + text;
    draft.text = picker?.secret == true ? next : ui.clean(next);
    refresh();
  }

  bool pickerKey(KeyboardEvent e, Picker picker) {
    if (picker.answer.isCompleted) return staleKey(e);
    final k = e.logicalKey;
    if (k == LogicalKey.escape) {
      if (picker.kind == PickerKind.approval && picker.showDetail) {
        picker.showDetail = false;
        picker.detailOffset = 0;
        refresh();
        return true;
      }
      ui.resolve(null);
      answer.clear();
      return true;
    }
    if (picker.textInput) {
      if (DateTime.now().isBefore(picker.armed)) return true;
      if (e.matches(LogicalKey.keyT, ctrl: true) &&
          picker.actions.containsKey('ctrl+t')) {
        ui.resolve(picker.actions['ctrl+t']);
        answer.clear();
        return true;
      }
      if (k == LogicalKey.enter) {
        ui.resolve(answer.text);
        answer.clear();
        return true;
      }
      return false;
    }
    final row = picker.options.elementAtOrNull(picker.selected);
    final data = row?.data;
    // Ctrl+H arrives as its own key only where the terminal reports
    // modifiers; the legacy byte is Backspace and stays Backspace.
    if (e.matches(LogicalKey.keyH, ctrl: true) &&
        picker.actions.containsKey('ctrl+h')) {
      ui.resolve(picker.actions['ctrl+h']);
      return true;
    }
    // A group title opens its settings with Enter or →.
    if (row != null &&
        row.group &&
        (k == LogicalKey.arrowRight ||
            k == LogicalKey.enter && !e.modifiers.hasAnyModifier)) {
      ui.resolve(row.value);
      return true;
    }
    // Rows such as "show all" act at once, even in a checklist.
    if (row != null &&
        row.command &&
        picker.multi &&
        (k == LogicalKey.space || k == LogicalKey.enter)) {
      ui.resolve(row.value);
      return true;
    }
    String? action;
    if (e.matches(LogicalKey.keyF, ctrl: true)) action = 'ctrl+f';
    if (e.matches(LogicalKey.keyR, ctrl: true)) action = 'ctrl+r';
    if (e.matches(LogicalKey.keyT, ctrl: true)) action = 'ctrl+t';
    // Told apart from Enter only where the terminal reports modifiers.
    if (k == LogicalKey.enter && e.isControlPressed) action = 'ctrl+enter';
    if (k == LogicalKey.arrowRight) action = 'right';
    if (picker.multi && k == LogicalKey.space) {
      final o = picker.options.elementAtOrNull(picker.selected);
      if (o != null && o.enabled && !o.heading && !o.group) {
        if (!picker.checked.remove(o.value)) picker.checked.add(o.value);
      }
      refresh();
      return true;
    }
    if (picker.multi && k == LogicalKey.enter) {
      final o = picker.options.elementAtOrNull(picker.selected);
      ui.resolve(
        picker.checked.isNotEmpty
            ? [
                for (final e in picker.entries)
                  if (!e.command && picker.checked.contains(e.value)) e.value,
              ].join('\n')
            : o != null && o.enabled && !o.heading
            ? o.value
            : '',
      );
      return true;
    }
    if (action != null && picker.actions.containsKey(action)) {
      if (action == 'ctrl+r' || data is String) {
        ui.resolve(
          '${picker.actions[action]} ${data is String ? data : ''}'.trimRight(),
        );
      }
      return true;
    }
    if (e.isControlPressed || e.isAltPressed || e.isMetaPressed) return true;
    final char =
        e.character ?? k.debugName.replaceFirst('key', '').toLowerCase();
    if (picker.kind == PickerKind.approval && char == 'd') {
      picker.showDetail = !picker.showDetail;
      picker.detailOffset = 0;
      refresh();
      return true;
    }
    final step = k == LogicalKey.arrowUp
        ? -1
        : k == LogicalKey.arrowDown
        ? 1
        : k == LogicalKey.pageUp
        ? -5
        : k == LogicalKey.pageDown
        ? 5
        : 0;
    if (picker.showDetail || picker.kind == PickerKind.help) {
      if (step != 0) {
        final total = picker.kind == PickerKind.approval
            ? numberedDiff(picker.detail).length
            : picker.detailLineCount ?? picker.detail.split('\n').length;
        picker.detailOffset = (picker.detailOffset + step).clamp(
          0,
          (total - 1).clamp(0, total),
        );
        refresh();
        return true;
      }
    }
    // Approvals ignore keys for a moment so type-ahead cannot answer them.
    if (picker.showDetail || DateTime.now().isBefore(picker.armed)) return true;
    if (step != 0 || k == LogicalKey.home || k == LogicalKey.end) {
      final last = picker.options.length - 1;
      if (last >= 0) {
        picker.selected = k == LogicalKey.home
            ? 0
            : k == LogicalKey.end
            ? last
            : (picker.selected + step).clamp(0, last);
        picker.settle(k == LogicalKey.end ? -1 : step);
      }
      refresh();
      return true;
    }
    if (k == LogicalKey.tab &&
        picker.options.elementAtOrNull(picker.selected)?.data is String) {
      final name = picker.options[picker.selected].data as String;
      ui.resolve('default $name');
      return true;
    }
    if (picker.filterable && k != LogicalKey.enter) {
      if (k == LogicalKey.backspace && picker.filter.isNotEmpty) {
        picker.filter = picker.filter.substring(0, picker.filter.length - 1);
      } else if (e.character != null) {
        picker.filter = ui.clean(picker.filter + e.character!);
      }
      picker.selected = 0;
      picker.settle();
      refresh();
      return true;
    }
    if (picker.kind == PickerKind.tasks && char == 'x') {
      if (row?.enabled == true && row?.key == 'x') {
        ui.resolve('cancel ${row!.value}');
      }
      return true;
    }
    Option? chosen;
    if (k == LogicalKey.enter ||
        picker.kind == PickerKind.rules &&
            (char == 'r' || k == LogicalKey.delete)) {
      chosen = row;
    } else {
      chosen = picker.options.where((o) => o.key == char).firstOrNull;
      final digit = int.tryParse(char);
      if (chosen == null &&
          digit != null &&
          digit > 0 &&
          picker.options.length <= 9 &&
          (picker.kind == PickerKind.question ||
              picker.kind == PickerKind.list)) {
        chosen = picker.options.elementAtOrNull(digit - 1);
      }
    }
    if (chosen?.enabled == true) ui.resolve(chosen!.value);
    return true;
  }

  void cyclePermissionMode() {
    final agent = ui.agent;
    final index = permissionModes.indexOf(agent.permissionMode);
    for (var offset = 1; offset <= permissionModes.length; offset++) {
      final next = permissionModes[(index + offset) % permissionModes.length];
      agent.permissionMode = next;
      if (agent.permissionMode == next) break;
    }
    refresh();
  }

  Future<void> searchHistory() async {
    final seen = <String>{};
    final entries = <Option>[];
    for (final h in history.reversed) {
      if (!seen.add(h)) continue;
      entries.add(Option(h.replaceAll('\n', ' '), h));
      if (entries.length == 200) break;
    }
    final picked = await ui.choose(
      Picker(
        ui.l('Search history', '搜索历史输入'),
        entries,
        filterable: true,
        detail: entries.isEmpty ? ui.l('No history yet.', '还没有历史输入。') : '',
        hint: ui.l(
          'type to filter · Enter use · Esc close',
          '输入筛选 · Enter 使用 · Esc 关闭',
        ),
      ),
    );
    if (picked != null) composer.text = picked;
    refresh();
  }
}
