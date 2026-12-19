import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'assistant_markdown.dart';
import 'composer_context.dart';
import 'demo.dart';
import 'theme.dart';
import 'package:nocterm/nocterm.dart';
import 'package:flutter_agent_harness/policy.dart' show permissionModes;
import '../app/approval_preview.dart';
import '../app/agent_settings.dart' show AgentAuthorityChanged;
import '../app/controller.dart'
    show expertAuthorizationNotice, harnessVersion, permissionModeSummary;
import '../app/conversation.dart';
import '../app/pickers.dart';
import '../app/history.dart';
import '../app/slash.dart';
import '../app/sessions.dart' show SessionSummary;
import '../app/text_width.dart';
import '../app/tool_summary.dart';
import '../app/usage.dart';
import '../app/welcome.dart';
import '../app/workspace_info.dart';

part 'keymap.dart';
part 'blocks.dart';
part 'panels.dart';

const _compactTerminalWidth = 60;

class HarnessApp extends StatefulComponent {
  final ConversationScreen screen;
  final void Function(int) exitApp;
  final bool animate;
  final void Function()? redrawTerminal;
  const HarnessApp(
    this.screen,
    this.exitApp, {
    this.animate = false,
    this.redrawTerminal,
  });
  @override
  State<HarnessApp> createState() => _HarnessState();
}

class _HarnessState extends State<HarnessApp> {
  ConversationScreen get ui => component.screen;
  final elapsed = Stopwatch();
  Timer? animation;
  String? pauseReason;
  late UsageTotals totals;
  ModelAttemptUsage? contextAttempt;
  void readStatus() {
    pauseReason = ui.agent.session?.transcript.pause?['reason'];
    final rows = ui.agent.rows;
    final attempts = modelUsage(rows);
    totals = UsageTotals(attempts);
    // Compaction requests use their own temporary prompt. After a commit,
    // an older request no longer describes the conversation's context.
    final compacted = rows.lastIndexWhere(
      (row) => row['type'] == 'compactionCommitted',
    );
    contextAttempt =
        (compacted < 0 ? attempts : modelUsage(rows.skip(compacted + 1)))
            .where((attempt) => !attempt.compaction)
            .lastOrNull;
  }

  final composer = TextEditingController(), answer = TextEditingController();

  /// Typed text waiting for an answered prompt to make way for the next one.
  String deferredDraft = '';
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

  PromptHistory get archive =>
      PromptHistory(ui.agent.store.directory, ui.agent.workspace);
  late final palette = Palette(monochrome);
  late final demo = DemoPlayer(ui, refresh);
  final history = <String>[];
  bool get monochrome =>
      ui.agent.config.flags.containsKey('--no-color') ||
      (ui.agent.env['NO_COLOR'] ?? '').isNotEmpty ||
      ui.agent.config.data['ui']?['color'] == 'never';
  String historyDraft = '';
  int historyIndex = 0, paletteIndex = 0;
  bool busy = false, expanded = false;
  bool selectingMember = false;
  bool keepRejectedDraft = false;
  DateTime? idleInterrupt;
  String hint = '';
  final pending = ComposerContext();
  String get queued => pending.queued;
  set queued(String value) => pending.queued = value;
  Process? shell;
  List<String>? files;
  int streamedChars = 0;
  @override
  void initState() {
    super.initState();
    ui.changed = refresh;
    ui.agent.onMemberRevoked = () {
      pending.reset();
      history.clear();
      historyDraft = '';
      historyIndex = 0;
      if (!keepRejectedDraft) composer.clear();
      keepRejectedDraft = false;
      answer.clear();
      for (final picker in ui.overlays.toList()) {
        if (!picker.answer.isCompleted) picker.answer.complete(null);
      }
      ui.overlays.clear();
      ui.intro.clear();
      ui.replay();
      ui.notice(
        ui.agent.memberRevocationDiagnostic ??
            'Agent authority changed. Select an authorized agent.',
      );
    };
    scroll.addListener(trackScroll);
    if (ui.agent.memberAuthorized) history.addAll(archive.read().map(ui.clean));
    historyIndex = history.length;
    readStatus();
    // A session that crashed mid-turn is recovered now, so an approval
    // that was open comes straight back instead of waiting for a message.
    scheduleMicrotask(() async {
      if (await recoverSession() || ui.agent.session?.transcript.pause != null)
        await submit('');
    });
    if (ui.agent.setupPending) {
      // Not run as a task: setup waits on the user, not on the model.
      scheduleMicrotask(() async {
        if (!await ui.firstRun()) component.exitApp(0);
        refresh();
      });
    }
    if (ui.agent.resumePicker) {
      ui.agent.resumePicker = false;
      scheduleMicrotask(() => run(() => ui.command('/resume')));
    }
  }

  void refresh() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    ui.agent.onMemberRevoked = null;
    animation?.cancel();
    final process = shell;
    if (process != null) {
      try {
        // Synchronous up to the signals: the app is about to exit.
        if (Platform.isWindows) {
          process.kill();
        } else {
          for (final pid in processTree(process.pid)) {
            Process.killPid(pid, ProcessSignal.sigkill);
          }
        }
      } catch (_) {
        process.kill();
      }
    }
    ui.detach();
    scroll.removeListener(trackScroll);
    composer.dispose();
    answer.dispose();
    scroll.dispose();
    super.dispose();
  }

  Future<void> reportOperationError(Object error) async {
    if (error is AgentAuthorityChanged) {
      try {
        await ui.agent.requireMemberAuthority();
      } on AgentAuthorityChanged {
        // The revocation observer owns the notice and the status bar.
        return;
      } catch (releaseError) {
        error = releaseError;
      }
    }
    if (!ui.agent.reportedReleaseError(error)) {
      ui.notice('${ui.l('Error', '错误')}: $error');
    }
  }

  /// Runs [work] as the active task: progress line, spinner and Esc.
  Future<void> run(Future<void> Function() work) async {
    busy = true;
    elapsed
      ..reset()
      ..start();
    streamedChars = 0;
    if (component.animate)
      animation = Timer.periodic(
        const Duration(milliseconds: 100),
        (_) => refresh(),
      );
    refresh();
    try {
      await work();
    } catch (e) {
      await reportOperationError(e);
    } finally {
      animation?.cancel();
      elapsed.stop();
      readStatus();
      busy = false;
      // The turn may have created or removed files; list them again on the
      // next @.
      files = null;
      hint = '';
      // The transcript and composer can both change height as a turn
      // settles. Clear the terminal's differential buffer at this boundary.
      component.redrawTerminal?.call();
      refresh();
    }
  }

  Future<void> submit(String raw, {bool followUp = false}) async {
    if (selectingMember) return;
    final message = ui.clean(raw).trim();
    final isCommand =
        message.startsWith('/') && !message.startsWith('//') || message == '?';
    final isShell = message.startsWith('!') && message.length > 1;
    final wasRevoked = ui.agent.memberRevoked;
    if (!isCommand && message.isNotEmpty && !ui.agent.memberAuthorized) {
      // Keep the text already in the editor. Never restore a captured value
      // after cleanup, which could overwrite subsequent input or Ctrl+C.
      if (!wasRevoked && composer.text == raw) keepRejectedDraft = true;
      refresh();
      return;
    }
    if (busy && isCommand) {
      composer.clear();
      try {
        await command(message);
      } catch (e) {
        await reportOperationError(e);
      }
      if (ui.agent.exiting) {
        // /exit while something runs: stop it, then leave once it settles.
        interrupt();
        while (busy) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        component.exitApp(0);
        return;
      }
      refresh();
      return;
    }
    scroll.scrollToBottom();
    composer.clear();
    paletteIndex = 0;
    if (busy) {
      if (!followUp &&
          !isShell &&
          message.isNotEmpty &&
          ui.agent.active != null &&
          !ui.agent.demo) {
        final text = message.startsWith('//') ? message.substring(1) : message;
        try {
          await ui.agent.steer(text);
        } on Object {
          restoreSteering([message]);
        }
      } else if (message.isNotEmpty) {
        hint = '';
        queued = message;
      }
      refresh();
      return;
    }
    ui.agent.deferredPause = false;
    hint = '';
    if (message.isNotEmpty &&
        ui.agent.memberAuthorized &&
        !raw.startsWith(' ') &&
        ui.agent.canRecallPrompt(message)) {
      archive.add(message);
      history.add(message);
      historyIndex = history.length;
      historyDraft = '';
    }
    final owner = ui.agent.member;
    await run(() async {
      if (isCommand) {
        await command(message);
        if (ui.agent.exiting) {
          component.exitApp(0);
          return;
        }
      } else if (isShell) {
        await runShell(message.substring(1).trim());
      } else if (message.isNotEmpty && ui.agent.demo) {
        await demo.handle(message);
      } else if (message.isNotEmpty) {
        final text = message.startsWith('//') ? message.substring(1) : message;
        final context = pending.takeOutput();
        await ui.agent.turn('$context$text');
      }
      if (!ui.agent.deferredPause && ui.agent.session?.transcript.pause != null)
        await ui.handlePause();
    });
    final drafts = [...ui.steeringDrafts];
    ui.steeringDrafts.clear();
    if (ui.agent.memberRevoked || !identical(owner, ui.agent.member)) return;
    if (queued.isNotEmpty) {
      final next = queued;
      queued = '';
      if (ui.agent.lastTurnStatus == 'completed' || ui.agent.demo) {
        final followUp = submit(next);
        if (drafts.isNotEmpty) restoreSteering(drafts);
        await followUp;
        return;
      } else {
        composer.text = [
          next,
          if (composer.text.isNotEmpty) composer.text,
        ].join('\n');
        refresh();
      }
    }
    if (drafts.isNotEmpty) restoreSteering(drafts);
  }

  void restoreSteering(List<String> drafts) {
    if (ui.agent.memberRevoked) return;
    composer.text = [
      ...drafts,
      if (composer.text.isNotEmpty) composer.text,
    ].join('\n');
    ui.notice(
      ui.l('Undelivered steering returned to the composer.', '未送达的引导已放回输入框。'),
    );
  }

  /// Runs a slash command. Shell output waiting to go with the next message
  /// belongs to the session it was run in, so a switch drops it.
  Future<void> command(String message) async {
    final before = ui.agent.session?.directory.path;
    final member = ui.agent.member;
    final selecting =
        message.startsWith('/') && parseSlash(message).first == '/agents';
    if (selecting) pending.checkMemberSwitch();
    if (selecting) selectingMember = true;
    try {
      await ui.command(message);
    } finally {
      if (selecting) selectingMember = false;
      if (ui.agent.member != member) {
        pending.reset();
        history
          ..clear()
          ..addAll(archive.read().map(ui.clean));
        historyIndex = history.length;
        historyDraft = '';
      }
      if (ui.agent.session?.directory.path != before) {
        pending.reset();
        await recoverSession();
      }
    }
  }

  /// Records recovery for a crashed turn of the open session and redraws
  /// it. Returns whether anything was recovered.
  Future<bool> recoverSession() async {
    final session = ui.agent.session;
    if (session == null ||
        ui.agent.active != null ||
        ui.agent.expertOwner != null)
      return false;
    try {
      if (!await session.recover(onInputStatus: ui.event)) return false;
    } on Object catch (e) {
      await reportOperationError(e);
      return false;
    }
    ui.replay();
    refresh();
    return true;
  }

  /// `!command`: runs in the workspace through the user's shell. The output
  /// is shown here and sent along with the next message.
  Future<void> runShell(String command) async {
    final task = pending.startLocalTask();
    String? output;
    final l = ui.l;
    final b = ToolBlock('!', ui.clean(command));
    ui.push(b);
    final watch = Stopwatch()..start();
    final out = <String>[];
    final subscriptions = <StreamSubscription<String>>[];
    try {
      await ui.agent.requireMemberAuthority();
      final process = await Process.start(
        Platform.isWindows ? 'cmd' : '/bin/sh',
        [Platform.isWindows ? '/c' : '-c', command],
        workingDirectory: ui.agent.workspace.path,
      );
      shell = process;
      // Nothing is typed into the command; `!cat` must not wait for input.
      unawaited(process.stdin.close().catchError((Object _) {}));
      void collect(String line) {
        final text = ui.clean(line);
        out.add(
          text.length > maxShellLine
              ? '${text.substring(0, maxShellLine)}…'
              : text,
        );
        if (out.length > 2000) out.removeAt(0);
        b.lastLine = out.last;
      }

      final done = <Future<void>>[];
      for (final pipe in [process.stdout, process.stderr]) {
        final finished = Completer<void>();
        subscriptions.add(
          pipe
              .transform(const Utf8Decoder(allowMalformed: true))
              .transform(const LineSplitter())
              .listen(
                collect,
                onDone: finished.complete,
                onError: (Object _) {
                  if (!finished.isCompleted) finished.complete();
                },
                cancelOnError: true,
              ),
        );
        done.add(finished.future);
      }
      final code = await process.exitCode;
      // A background child can hold the pipes open after the shell exits;
      // show what arrived instead of waiting for it.
      await Future.wait(
        done,
      ).timeout(const Duration(milliseconds: 500), onTimeout: () => const []);
      final killed = b.state == ToolState.failed;
      b
        ..state = code == 0 && !killed ? ToolState.ok : ToolState.failed
        ..summary = killed
            ? '${l('interrupted', '已中断')} · ${seconds(watch.elapsed)}'
            : code == 0
            ? seconds(watch.elapsed)
            : '${l('exit $code', '退出码 $code')} · ${seconds(watch.elapsed)}'
        ..lastLine = ''
        ..note = l(
          'Output goes to the model with your next message.',
          '输出会随下一条消息发给模型',
        );
      b.output.addAll(out);
      final tail = out.length > 200 ? out.sublist(out.length - 200) : out;
      await ui.agent.requireMemberAuthority();
      output =
          '<terminal-output command="${command.replaceAll('"', "'")}" exit="$code">\n${ui.agent.config.redact(tail.join('\n'))}\n</terminal-output>\n';
    } on AgentAuthorityChanged {
      rethrow;
    } catch (e) {
      b
        ..state = ToolState.failed
        ..summary = ui.clean(e is ProcessException ? e.message : '$e')
        ..lastLine = '';
      b.output.addAll(out);
    } finally {
      for (final s in subscriptions) {
        unawaited(s.cancel());
      }
      shell = null;
      pending.finishLocalTask(task, output: output);
    }
  }

  /// Longest line kept from `!` output; minified files stay readable.
  static const maxShellLine = 2000;

  /// [root] and every process below it, children last-started first.
  static List<int> processTree(int root) {
    final rows = Process.runSync('/bin/ps', ['-A', '-o', 'pid=,ppid=']);
    final children = <int, List<int>>{};
    for (final line in const LineSplitter().convert(rows.stdout.toString())) {
      final parts = line.trim().split(RegExp(r'\s+'));
      if (parts.length != 2) continue;
      final child = int.tryParse(parts[0]), parent = int.tryParse(parts[1]);
      if (child != null && parent != null) (children[parent] ??= []).add(child);
    }
    final tree = <int>[];
    void walk(int pid) {
      if (tree.contains(pid)) return;
      tree.add(pid);
      for (final c in children[pid] ?? const <int>[]) {
        walk(c);
      }
    }

    walk(root);
    return tree.reversed.toList();
  }

  /// Stops a `!` command and everything it started. Killing only the shell
  /// would leave pipelines and background children running.
  static Future<void> killTree(int root) async {
    if (Platform.isWindows) {
      await Process.run('taskkill', ['/PID', '$root', '/T', '/F']);
      return;
    }
    final tree = processTree(root);
    for (final signal in [ProcessSignal.sigterm, ProcessSignal.sigkill]) {
      for (final pid in tree) {
        Process.killPid(pid, signal);
      }
      if (signal == ProcessSignal.sigterm)
        await Future<void>.delayed(const Duration(milliseconds: 300));
    }
  }

  /// Interrupts whatever is running. Returns false when idle.
  bool interrupt() {
    final active = ui.agent.interruptibleTurn;
    if (active != null) {
      if (!active.cancelled) {
        active.cancel();
        ui.resolve(null);
        hint = ui.l('Interrupting…', '正在中断…');
      }
      return true;
    }
    if (demo.running) {
      demo.cancel();
      ui.resolve(null);
      return true;
    }
    final process = shell;
    if (process != null) {
      for (final b in ui.blocks.reversed.whereType<ToolBlock>()) {
        if (b.name == '!' && b.state == ToolState.running) {
          b.state = ToolState.failed;
          break;
        }
      }
      unawaited(killTree(process.pid).catchError((Object _) => process.kill()));
      return true;
    }
    return false;
  }

  List<String> get matches {
    final q = composer.text;
    if (!q.startsWith('/') || q.contains(' ') || q.startsWith('//')) {
      return [];
    }
    final prefix = slashUsage.keys
        .where(
          (k) =>
              ui.agent.commandAvailable(k) && k.startsWith(q) && k != '/quit',
        )
        .toList();
    return prefix.isEmpty
        ? slashUsage.keys
              .where((k) => ui.agent.commandAvailable(k) && distance(k, q) <= 2)
              .toList()
        : prefix;
  }

  /// The `@token` being typed at the end of the composer.
  String? get mention {
    final m = RegExp(r'(?:^|\s)@([^\s@]*)$').firstMatch(composer.text);
    return m?[1];
  }

  List<String> get fileMatches {
    final q = mention;
    if (q == null) return [];
    files ??= workspaceFiles(ui.agent.workspace);
    final query = q.toLowerCase();
    final scored = <(int, String)>[];
    for (final f in files!) {
      final lower = f.toLowerCase();
      final i = lower.indexOf(query);
      if (i < 0) continue;
      final base = lower.lastIndexOf('/') + 1;
      scored.add((i == 0 ? 0 : (i >= base ? 1 : 2), f));
    }
    scored.sort(
      (a, b) => a.$1 != b.$1 ? a.$1 - b.$1 : a.$2.length - b.$2.length,
    );
    return scored.take(50).map((e) => e.$2).toList();
  }

  void complete(String value) {
    final text = composer.text;
    final at = text.lastIndexOf('@');
    composer.text = '${text.substring(0, at)}@$value ';
    paletteIndex = 0;
    refresh();
  }

  String get spinner {
    final frames =
        ui.agent.config.data['ui']?['ascii'] == true ||
            ui.agent.env['TERM'] == 'linux' ||
            ui.agent.env['HARNESS_ASCII'] == '1'
        ? ['|', '/', '-', '\\']
        : ['⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏'];
    return component.animate
        ? frames[(DateTime.now().millisecondsSinceEpoch ~/ 100) % frames.length]
        : '*';
  }

  @override
  Component build(BuildContext context) => LayoutBuilder(
    builder: (context, c) {
      final width = c.maxWidth.toInt();
      if (width < 40 || c.maxHeight < 10)
        return Column(
          children: [
            Text(
              ui.l(
                'Terminal too small (need 40×10, have $width×${c.maxHeight.toInt()}). Resize or use --plain.',
                '终端太小（至少 40×10，当前 $width×${c.maxHeight.toInt()}）。请调大窗口或使用 --plain。',
              ),
            ),
            composerField(),
          ],
        );
      alignTools();
      final picker = ui.picker;
      final inline = picker != null && !picker.textInput;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (ui.agent.demo) demoBanner(width),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 1),
              child: ListView.builder(
                controller: scroll,
                itemCount: ui.blocks.length,
                itemBuilder: (_, i) => spaced(i, width - 2),
              ),
            ),
          ),
          if (anchorLines != null && ui.lineCount > anchorLines!)
            Text(
              ui.l(
                ' ↓ ${ui.lineCount - anchorLines!} new lines (End)',
                ' ↓ ${ui.lineCount - anchorLines!} 行新内容（End 跳到底部）',
              ),
              style: TextStyle(color: palette.amber),
            ),
          if (inline)
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: c.maxHeight - 4),
              child: Focusable(
                focused: true,
                onKeyEvent: (event) => inlinePickerKey(event, picker),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 1),
                  child: pickerPanel(
                    picker,
                    width - 2,
                    (c.maxHeight - 4).floor(),
                  ),
                ),
              ),
            )
          else if (picker != null)
            Padding(
              padding: const EdgeInsets.only(left: 1),
              child: Text(
                '◆ ${ui.clean(picker.title)}',
                style: palette.style(color: palette.amber, bold: true),
              ),
            )
          else
            ...completions(width - 2),
          ?progressLine(width),
          if (!inline) inputBox(),
          if (queued.isNotEmpty && !inline) queuedLine(width),
          statusBar(width),
        ],
      );
    },
  );
}
