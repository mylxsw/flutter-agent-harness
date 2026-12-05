part of 'app.dart';

extension _Keyboard on _HarnessState {
  bool key(KeyboardEvent e) {
    final k = e.logicalKey, picker = ui.picker;
    if (e.matches(LogicalKey.keyC, ctrl: true)) {
      if (ui.agent.active != null) {
        if (ui.agent.active!.cancelled) {
          component.exitApp(130);
          return true;
        }
        if (queued.isNotEmpty) {
          composer.text = queued;
          queued = '';
        }
        ui.agent.active!.cancel();
        ui.resolve(null);
        hint = 'Cancelling…';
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
        hint = 'Press Ctrl+C again to exit';
      }
      refresh();
      return true;
    }
    idleInterrupt = null;
    if (picker == null &&
        e.matches(LogicalKey.keyU, ctrl: true) &&
        composer.text.isEmpty) {
      queued = '';
      hint = '';
      refresh();
      return true;
    }
    if (picker != null) {
      if (k == LogicalKey.escape) {
        ui.resolve(null);
        answer.clear();
        return true;
      }
      if (picker.textInput) {
        if (k == LogicalKey.enter) {
          ui.resolve(answer.text);
          answer.clear();
          return true;
        }
        return false;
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
      if (picker.showDetail || picker.kind == PickerKind.help) {
        final step = k == LogicalKey.arrowUp
            ? -1
            : k == LogicalKey.arrowDown
            ? 1
            : k == LogicalKey.pageUp
            ? -5
            : k == LogicalKey.pageDown
            ? 5
            : 0;
        if (step != 0) {
          picker.detailOffset = (picker.detailOffset + step).clamp(
            0,
            picker.detail.split('\n').length - 1,
          );
          refresh();
          return true;
        }
      }
      if (picker.showDetail || DateTime.now().isBefore(picker.armed))
        return true;
      final step = k == LogicalKey.arrowUp
          ? -1
          : k == LogicalKey.arrowDown
          ? 1
          : k == LogicalKey.pageUp
          ? -5
          : k == LogicalKey.pageDown
          ? 5
          : 0;
      if (step != 0 || k == LogicalKey.home || k == LogicalKey.end) {
        final last = picker.options.length - 1;
        if (last >= 0)
          picker.selected = k == LogicalKey.home
              ? 0
              : k == LogicalKey.end
              ? last
              : (picker.selected + step).clamp(0, last);
        refresh();
        return true;
      }
      if (picker.filterable && k != LogicalKey.enter) {
        if (k == LogicalKey.backspace && picker.filter.isNotEmpty) {
          picker.filter = picker.filter.substring(0, picker.filter.length - 1);
        } else if (e.character != null) {
          picker.filter = ui.clean(picker.filter + e.character!);
        }
        picker.selected = 0;
        refresh();
        return true;
      }
      Option? chosen;
      if (picker.kind == PickerKind.rules &&
              (char == 'r' || k == LogicalKey.delete) ||
          k == LogicalKey.enter && picker.kind != PickerKind.confirm) {
        chosen = picker.options.elementAtOrNull(picker.selected);
      } else {
        chosen = picker.options.where((o) => o.key == char).firstOrNull;
        final digit = int.tryParse(char);
        if (digit != null &&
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
    if (e.matches(LogicalKey.keyD, ctrl: true) &&
        composer.text.isEmpty &&
        !busy) {
      component.exitApp(0);
      return true;
    }
    if (e.matches(LogicalKey.keyO, ctrl: true)) {
      expanded = !expanded;
      refresh();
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
    if (options.isNotEmpty) {
      if (k == LogicalKey.tab) {
        composer.text = '${options[paletteIndex % options.length]} ';
        refresh();
        return true;
      }
      if (k == LogicalKey.arrowDown || k == LogicalKey.arrowUp) {
        paletteIndex =
            (paletteIndex + (k == LogicalKey.arrowDown ? 1 : -1)) %
            options.length;
        refresh();
        return true;
      }
      if (k == LogicalKey.enter && !slashUsage.containsKey(composer.text)) {
        unawaited(submit(options[paletteIndex % options.length]));
        return true;
      }
    }
    if ((k == LogicalKey.arrowUp || k == LogicalKey.arrowDown) &&
        !composer.text.contains('\n') &&
        history.isNotEmpty) {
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
}
