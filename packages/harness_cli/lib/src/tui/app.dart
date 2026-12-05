import 'dart:async';
import 'assistant_markdown.dart';
import 'package:nocterm/nocterm.dart';
import 'package:path/path.dart' as path;
import '../app/conversation.dart';
import '../app/pickers.dart';
import '../app/history.dart';
import '../app/slash.dart';

part 'keymap.dart';
part 'blocks.dart';

class HarnessApp extends StatefulComponent {
  final ConversationScreen screen;
  final void Function(int) exitApp;
  final bool animate;
  const HarnessApp(this.screen, this.exitApp, {this.animate = false});
  @override
  State<HarnessApp> createState() => _HarnessState();
}

class _HarnessState extends State<HarnessApp> {
  ConversationScreen get ui => component.screen;
  final elapsed = Stopwatch();
  Timer? animation;
  String? pauseReason;
  int tokens = 0;
  void readStatus() {
    pauseReason = ui.agent.session?.transcript.pause?['reason'];
    final (incoming, outgoing) = ui.agent.usage();
    tokens = incoming + outgoing;
  }

  final composer = TextEditingController(), answer = TextEditingController();
  final scroll = AutoScrollController();
  int? anchorLines;
  void trackScroll() {
    final next = scroll.isAutoScrollEnabled
        ? null
        : anchorLines ?? ui.lineCount;
    if (next != anchorLines) {
      anchorLines = next;
      scheduleMicrotask(refresh);
    }
  }

  late final archive = PromptHistory(
    ui.agent.store.directory,
    ui.agent.workspace,
  );
  final history = <String>[];
  bool get monochrome =>
      ui.agent.config.flags.containsKey('--no-color') ||
      ui.agent.env.containsKey('NO_COLOR') ||
      ui.agent.config.data['ui']?['color'] == 'never';
  String historyDraft = '';
  int historyIndex = 0, paletteIndex = 0;
  bool busy = false, expanded = false;
  DateTime? idleInterrupt;
  String hint = '', queued = '';
  @override
  void initState() {
    super.initState();
    ui.changed = refresh;
    scroll.addListener(trackScroll);
    history.addAll(archive.read().map(ui.clean));
    historyIndex = history.length;
    readStatus();
    if (ui.agent.session?.transcript.pause != null)
      scheduleMicrotask(() => submit(''));
  }

  void refresh() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    animation?.cancel();
    ui.detach();
    scroll.removeListener(trackScroll);
    composer.dispose();
    answer.dispose();
    scroll.dispose();
    super.dispose();
  }

  Future<void> submit(String raw) async {
    final message = ui.clean(raw).trim();
    if (busy && message.startsWith('/') && !message.startsWith('//')) {
      composer.clear();
      try {
        await ui.command(message);
      } catch (e) {
        ui.notice('Error: $e');
      }
      refresh();
      return;
    }
    scroll.scrollToBottom();
    composer.clear();
    paletteIndex = 0;
    if (busy) {
      if (message.isNotEmpty) {
        hint = queued.isEmpty ? 'Follow-up queued' : 'Replaced queued message';
        queued = message;
      }
      refresh();
      return;
    }
    busy = true;
    elapsed
      ..reset()
      ..start();
    if (component.animate)
      animation = Timer.periodic(
        const Duration(milliseconds: 100),
        (_) => refresh(),
      );
    ui.agent.deferredPause = false;
    hint = '';
    refresh();
    try {
      if (message.isNotEmpty && !raw.startsWith(' ')) {
        archive.add(message);
        history.add(message);
        historyIndex = history.length;
        historyDraft = '';
      }
      if (message.startsWith('/') && !message.startsWith('//') ||
          message == '?') {
        await ui.command(message);
        if (ui.agent.exiting) {
          component.exitApp(0);
          return;
        }
      } else if (message.isNotEmpty) {
        await ui.agent.turn(
          message.startsWith('//') ? message.substring(1) : message,
        );
      }
      if (!ui.agent.deferredPause && ui.agent.session?.transcript.pause != null)
        await ui.handlePause();
    } catch (e) {
      ui.notice('Error: $e');
    } finally {
      animation?.cancel();
      elapsed.stop();
      readStatus();
      busy = false;
      hint = '';
      refresh();
    }
    if (queued.isNotEmpty) {
      final next = queued;
      queued = '';
      if (ui.agent.lastTurnStatus == 'completed') {
        await submit(next);
      } else {
        composer.text = next;
        refresh();
      }
    }
  }

  List<String> get matches {
    final q = composer.text;
    if (!q.startsWith('/') || q.contains(' ') || q.startsWith('//')) return [];
    final prefix = slashUsage.keys.where((k) => k.startsWith(q)).toList();
    return prefix.isEmpty
        ? slashUsage.keys.where((k) => distance(k, q) <= 2).toList()
        : prefix;
  }

  @override
  Component build(BuildContext context) => LayoutBuilder(
    builder: (context, c) {
      final agent = ui.agent, picker = ui.picker;
      final width = c.maxWidth;
      final options = matches;
      final id = agent.session?.directory.path;
      final frames =
          agent.config.data['ui']?['ascii'] == true ||
              agent.env['TERM'] == 'linux' ||
              agent.env['HARNESS_ASCII'] == '1'
          ? ['|', '/', '-', '\\']
          : ['⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏'];
      final spinner = component.animate
          ? frames[(elapsed.elapsedMilliseconds ~/ 100) % frames.length]
          : '*';
      final status = hint.isNotEmpty
          ? hint
          : picker?.runtimePrompt == true
          ? picker?.kind == PickerKind.approval
                ? 'Waiting for approval'
                : 'Waiting for your answer'
          : agent.active != null
          ? '$spinner Running ${elapsed.elapsed.inSeconds}s'
          : pauseReason != null
          ? 'Paused: ${pauseLabel(pauseReason!)}'
          : 'Ready';
      final tier = agent.tier.toUpperCase().replaceAll('_', '-');
      final header =
          ' · ${path.basename(agent.workspace.path)}${width >= 55 ? ' · ${agent.profile['model']} · ${id == null ? 'new' : path.basename(id).substring(0, 8)} · no sandbox' : ''}';
      final placeholder = picker?.textInput == true
          ? 'Type your answer…'
          : agent.active != null
          ? 'Type to queue a follow-up · Ctrl+C to cancel'
          : pauseReason != null
          ? 'Turn paused · Enter on empty input to review'
          : 'Ask harness to read, change or run code · / for commands';
      final controller = picker?.textInput == true ? answer : composer;
      final input = TextField(
        key: ValueKey(picker?.textInput == true),
        controller: controller,
        focused: true,
        maxLines: 8,
        minLines: 1,
        showCursor: !monochrome,
        onKeyEvent: key,
        onSubmitted: submit,
        onChanged: (s) {
          final edit = picker?.textInput == true ? answer : composer;
          final safe = ui.clean(s);
          if (s != safe) edit.text = safe;
          paletteIndex = 0;
          refresh();
        },
        onPaste: (s) {
          final edit = picker?.textInput == true ? answer : composer;
          if (picker != null && !picker.textInput) {
            if (picker.filterable) {
              picker.filter = ui.clean(picker.filter + s);
              picker.selected = 0;
              refresh();
            }
            return true;
          }
          final start = edit.selection.start.clamp(0, edit.text.length);
          final end = edit.selection.end.clamp(start, edit.text.length);
          edit.text = ui.clean(edit.text.replaceRange(start, end, s));
          refresh();
          return true;
        },
      );
      // Nocterm 0.9 caches placeholder text during layout. Paint the hint
      // independently so changing turn state preserves the active editor.
      final field = Stack(
        key: const ValueKey('composer'),
        children: [
          Text(
            controller.text.isEmpty ? ' $placeholder' : '',
            style: TextStyle(
              color: monochrome ? null : Colors.gray,
              fontWeight: FontWeight.dim,
            ),
          ),
          input,
        ],
      );
      if (width < 40 || c.maxHeight < 10)
        return Column(
          children: [
            Text(
              'Terminal too small (need 40×10, have ${width.toInt()}×${c.maxHeight.toInt()}). Resize or use --plain.',
            ),
            field,
          ],
        );
      final palette = options
          .skip((paletteIndex - 4).clamp(0, options.length))
          .take(6);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          RichText(
            maxLines: 1,
            text: TextSpan(
              children: [
                TextSpan(
                  text: 'harness · ',
                  style: TextStyle(
                    color: monochrome ? null : Colors.cyan,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                TextSpan(
                  text: tier,
                  style: TextStyle(
                    color: monochrome
                        ? null
                        : tier == 'YOLO'
                        ? Colors.red
                        : tier == 'SAFE'
                        ? Colors.green
                        : Colors.yellow,
                    fontWeight: FontWeight.bold,
                    reverse: tier == 'YOLO',
                  ),
                ),
                TextSpan(text: ui.clean(header)),
              ],
            ),
          ),
          Expanded(
            child: ListView.builder(
              controller: scroll,
              itemCount: ui.blocks.length,
              itemBuilder: (_, i) => block(ui.blocks[i]),
            ),
          ),
          if (anchorLines != null && ui.lineCount > anchorLines!)
            Text('↓ ${ui.lineCount - anchorLines!} new lines (End)'),
          if (picker != null)
            Flexible(
              child: box(
                Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      ui.clean(picker.title),
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    if (picker.filterable)
                      Text('Filter: ${ui.clean(picker.filter)}'),
                    if (picker.detail.isNotEmpty) pickerDetail(picker),
                    if (!picker.showDetail)
                      for (final (i, o)
                          in picker.options.indexed
                              .skip(
                                (picker.selected - 3).clamp(
                                  0,
                                  picker.options.length,
                                ),
                              )
                              .take(6))
                        Text(
                          ui.clean(
                            "${i == picker.selected ? '›' : ' '} ${o.key == null ? '' : '[${o.key}] '}${o.label}",
                          ),
                          style: TextStyle(reverse: i == picker.selected),
                        ),
                    Text(
                      picker.showDetail
                          ? '↑↓ scroll · d return'
                          : picker.kind == PickerKind.rules
                          ? '↑↓ select · r revoke · Esc close'
                          : picker.kind == PickerKind.approval
                          ? '↑↓ select · d diff · Esc deny'
                          : '↑↓ select · Enter confirm · Esc close',
                    ),
                  ],
                ),
              ),
            )
          else if (options.isNotEmpty)
            for (final option in palette)
              Text(
                '${option == options[paletteIndex % options.length] ? '›' : ' '} ${slashUsage[option]}',
              ),
          field,
          Text(
            "$status${tokens == 0 ? '' : ' · $tokens tokens'} · / commands · Ctrl+C ${busy ? 'cancel' : 'exit'}",
            maxLines: 1,
          ),
        ],
      );
    },
  );
}
