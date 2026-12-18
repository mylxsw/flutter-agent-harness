import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'package:flutter_agent_harness/runtime.dart' show Cancellation, Json;
import 'strategy_screen.dart';
import 'theme.dart';
import 'package:path/path.dart' as path;
import 'package:nocterm/nocterm.dart';
import '../app/controller.dart';
import '../app/host.dart' show IoTerminal;
import 'app.dart';
import '../app/conversation.dart';
import '../app/welcome.dart';
import '../app/workspace_info.dart';

class _Backend extends StdioBackend {
  final IoTerminal? host;
  _Backend(this.host);
  // Keep POSIX stdin open while raw mode is restored. Plain fallback can
  // subscribe to the same byte stream after a failed initialization.
  late final Stream<List<int>>? _source = !Platform.isWindows && host != null
      ? host!.bytes
      : super.inputStream?.asBroadcastStream();
  late final _input = _source?.expand(_keyPackets);
  bool _pasting = false;
  int _markerIndex = 0;

  // Nocterm batches every character in a single read as a paste, including
  // Enter and Tab. The CSI parser also expects unmodified arrows in their
  // own packets. Deliver these independently outside bracketed paste.
  Iterable<List<int>> _keyPackets(List<int> bytes) sync* {
    const startPaste = [27, 91, 50, 48, 48, 126];
    const endPaste = [27, 91, 50, 48, 49, 126];
    var start = 0;
    for (var i = 0; i < bytes.length; i++) {
      final byte = bytes[i];
      if (!_pasting &&
          byte == 27 &&
          i + 2 < bytes.length &&
          bytes[i + 1] == 91 &&
          bytes[i + 2] >= 65 &&
          bytes[i + 2] <= 68 &&
          (i == start || bytes[i - 1] != 27)) {
        if (start < i) yield bytes.sublist(start, i);
        yield bytes.sublist(i, i + 3);
        i += 2;
        start = i + 1;
        _markerIndex = 0;
        continue;
      }
      final marker = _pasting ? endPaste : startPaste;
      if (byte == marker[_markerIndex]) {
        if (++_markerIndex == marker.length) {
          _pasting = !_pasting;
          _markerIndex = 0;
        }
      } else {
        _markerIndex = byte == 27 ? 1 : 0;
      }
      if (_pasting || (byte != 3 && byte != 9 && byte != 10 && byte != 13)) {
        continue;
      }
      // Preserve the escape prefix for an Alt-modified key. Ctrl+C must
      // remain its own key so adjacent input cannot turn it into a paste.
      final keyStart = byte != 3 && i > start && bytes[i - 1] == 27 ? i - 1 : i;
      if (start < keyStart) yield bytes.sublist(start, keyStart);
      yield bytes.sublist(keyStart, i + 1);
      start = i + 1;
    }
    if (start < bytes.length) yield start == 0 ? bytes : bytes.sublist(start);
  }

  @override
  Stream<List<int>>? get inputStream => _input;
  final _redraw = StreamController<Size>.broadcast(sync: true);

  @override
  Stream<Size> get resizeStream => Stream.multi((out) {
    final system = super.resizeStream?.listen(out.addSync);
    final redraw = _redraw.stream.listen(out.addSync);
    out.onCancel = () async {
      await system?.cancel();
      await redraw.cancel();
    };
  });

  void redraw(Size size) {
    // Nocterm invalidates its differential frame buffer on a size change.
    _redraw.add(Size(size.width + 1, size.height));
    _redraw.add(size);
  }

  @override
  void dispose() {
    restored = true;
    if (_terminalSettings != null) disableRawMode();
    unawaited(_redraw.close());
    super.dispose();
  }

  ({String device, String settings})? _terminalSettings;

  // The POSIX line discipline can discard queued output on VINTR, leaving
  // the renderer's differential buffer ahead of the actual screen. Read
  // Ctrl+C as a key instead, in order with adjacent input. Other signal
  // characters keep their existing settings.
  @override
  void enableRawMode() {
    if ((Platform.isMacOS || Platform.isLinux) &&
        stdin.hasTerminal &&
        _terminalSettings == null) {
      final device = _stdinDevice();
      if (device != null) {
        final settings = _stty(device, ['-g']);
        if (settings != null &&
            settings.isNotEmpty &&
            _stty(device, ['intr', 'undef']) != null) {
          _terminalSettings = (device: device, settings: settings);
        }
      }
    }
    super.enableRawMode();
  }

  @override
  void disableRawMode() {
    final saved = _terminalSettings;
    if (saved == null || _stty(saved.device, [saved.settings]) == null) {
      super.disableRawMode();
    } else {
      _terminalSettings = null;
    }
  }

  // The controlling terminal may differ from stdin. Resolve fd 0 itself,
  // since Process.runSync cannot inherit it.
  String? _stdinDevice() {
    final ttyname = DynamicLibrary.process()
        .lookupFunction<
          Pointer<Uint8> Function(Int32),
          Pointer<Uint8> Function(int)
        >('ttyname');
    final name = ttyname(0);
    if (name == nullptr) return null;
    var length = 0;
    while (name[length] != 0) {
      length++;
    }
    return utf8.decode(name.asTypedList(length), allowMalformed: true);
  }

  String? _stty(String device, List<String> options) {
    try {
      final executable = File('/bin/stty').existsSync()
          ? '/bin/stty'
          : '/usr/bin/stty';
      final result = Process.runSync(executable, [
        Platform.isMacOS ? '-f' : '-F',
        device,
        ...options,
      ]);
      return result.exitCode == 0 ? (result.stdout as String).trim() : null;
    } on ProcessException {
      return null;
    }
  }

  // The framework maps its shutdown stream to Ctrl+C. Handle SIGTERM
  // separately so it cannot race with a synthetic key during shutdown.
  @override
  Stream<void>? get shutdownStream => Platform.isWindows
      ? super.shutdownStream
      : ProcessSignal.sigint.watch().map((_) {});

  void stop(TerminalBinding? binding) {
    if (restored) return;
    binding?.shutdown();
    restored = true;
  }

  void restoreTitle() => super.writeRaw('\x1b[23;0t');

  // TerminalBinding already ends the event loop before requesting exit.
  // Let Harness finish session cleanup before its executable exits.
  @override
  void requestExit([int exitCode = 0]) {}

  bool restored = false, editorOpen = false;
  @override
  void writeRaw(String data) {
    if (!restored && !editorOpen) super.writeRaw(data);
  }
}

class _HarnessTerminal extends Terminal {
  _HarnessTerminal(super.backend);
  // Paste stays inside the composer instead of sending OSC 52 to the host.
  @override
  void writeClipboardCopy(String text) {}
  bool left = false;
  @override
  void enterAlternateScreen() {
    left = false;
    super.enterAlternateScreen();
  }

  @override
  void leaveAlternateScreen() {
    super.leaveAlternateScreen();
    left = true;
  }

  @override
  void clear() {
    if (!left) super.clear();
  }
}

// Subscribe before terminal initialization, and keep listening until the
// caller has restored the TTY and joined any in-flight work.
class _TerminalTermination {
  _TerminalTermination(IoTerminal? host, void Function() stop) {
    if (host == null || Platform.isWindows) return;
    _subscription = ProcessSignal.sigterm.watch().listen((_) {
      if (requested) return;
      requested = true;
      stop();
    });
  }

  StreamSubscription<ProcessSignal>? _subscription;
  bool requested = false;

  Future<void> close() async => await _subscription?.cancel();
}

class TuiUnavailable implements Exception {}

Future<int> runTui(AgentController agent) async {
  final ui = ConversationScreen(agent);
  agent.view = ui;
  agent.initialize(banner: false);
  ui.intro.add(WelcomeBlock.of(agent));
  final note = agent.startupNote;
  if (note != null) ui.intro.add(Block(BlockKind.notice, note));
  ui.replay();
  await agent.attached;
  final title = homePath(agent.workspace.path, agent.env);
  final host = agent.config.host.terminal;
  final backend = _Backend(host is IoTerminal ? host : null);
  TerminalBinding? binding;
  final termination = _TerminalTermination(
    backend.host,
    () => backend.stop(binding),
  );
  bool? echo, lines;
  bool firstFrame = false, titleSaved = false;
  var code = 0;
  try {
    echo = stdin.echoMode;
    lines = stdin.lineMode;
    await quietly(() async {
      final screen = _HarnessTerminal(backend);
      final terminal = TerminalBinding(screen);
      binding = terminal;
      terminal.initialize();
      agent.runEditor = (body) async {
        backend.host?.pauseInput();
        screen.showCursor();
        screen.leaveAlternateScreen();
        backend.writeRaw(EscapeCodes.disable.values.join() + '\x1b[0m');
        backend.disableRawMode();
        backend.editorOpen = true;
        try {
          return await body();
        } finally {
          final closed = backend.restored;
          backend.editorOpen = false;
          try {
            if (!closed) {
              backend.enableRawMode();
              screen.enterAlternateScreen();
              screen.hideCursor();
              backend.writeRaw(EscapeCodes.enable.values.join());
              screen.flush();
              backend.redraw(screen.size);
            }
          } finally {
            backend.host?.resumeInput();
          }
        }
      };
      // Save the window title, then name it after the workspace.
      backend.writeRaw('\x1b[22;0t\x1b]0;${ui.clean(title)} — harness\x07');
      titleSaved = true;
      terminal.addPostFrameCallback((_) {
        firstFrame = true;
      });
      terminal.attachRootComponent(
        HarnessApp(
          ui,
          (result) {
            code = result;
            backend.stop(terminal);
          },
          animate: true,
          redrawTerminal: () => backend.redraw(screen.size),
        ),
      );
      await terminal.runEventLoop();
    });
  } catch (_) {
    if (!firstFrame) throw TuiUnavailable();
    rethrow;
  } finally {
    try {
      if (titleSaved) backend.restoreTitle();
      backend.stop(binding);
      backend.dispose();
      if (lines != null) stdin.lineMode = lines;
      if (echo != null) stdin.echoMode = echo;
    } finally {
      await termination.close();
    }
  }
  final session = agent.session;
  final l = agent.l;
  final (:turns, usage: totals) = agent.logicalSummary;
  final tokens = totals.tokens == null
      ? l('usage unavailable', '用量暂无数据')
      : '${totals.complete ? '' : '≥'}${totals.tokens} ${l('tokens', 'token')}';
  final summary = agent.setupCancelled
      ? l(
          'Nothing changed. Run harness again, or harness init, when you are ready.',
          '没有做任何修改。准备好后重新运行 harness 或 harness init。',
        )
      : session == null
      ? l('Bye.', '再见。')
      : l(
          'Session ${path.basename(session.directory.path).substring(0, 8)} saved ($turns turns, $tokens). Resume with: harness -c, or pick one with harness --resume',
          '会话 ${path.basename(session.directory.path).substring(0, 8)} 已保存（$turns 轮，$tokens）。接着干：harness -c；选择会话：harness --resume',
        );
  agent.config.host.terminal.write('${ui.clean(summary)}\n');
  return termination.requested ? 143 : code;
}

/// Runs [body] with `print` discarded. Nocterm's input parser prints
/// debug lines, including the text of a bracketed paste, which may be a
/// key; nothing should write around the full-screen UI anyway.
Future<T> quietly<T>(Future<T> Function() body) => runZoned(
  body,
  zoneSpecification: ZoneSpecification(print: (_, _, _, _) {}),
);

/// Use the same terminal backend and restore modes before printing a result.
Future<({Json? result, bool terminated})> runStrategyTui(
  IoTerminal host, {
  required String heading,
  required String action,
  required Stream<Json> progress,
  required StrategyAction execute,
  required bool color,
}) async {
  final backend = _Backend(host);
  final lines = stdin.lineMode, echo = stdin.echoMode;
  TerminalBinding? binding;
  Json? result;
  bool closed = false;
  Future<Json>? active;
  Cancellation? cancellation;

  void cancelActive() {
    final signal = cancellation;
    cancellation = null;
    if (signal != null && !signal.cancelled) signal.cancel();
  }

  final termination = _TerminalTermination(host, () {
    try {
      cancelActive();
    } finally {
      backend.stop(binding);
    }
  });

  try {
    await quietly(() async {
      final terminal = TerminalBinding(_HarnessTerminal(backend));
      binding = terminal;
      terminal.initialize();
      terminal.attachRootComponent(
        StrategyScreen(
          heading: heading,
          action: action,
          progress: progress,
          execute: (signal, resume) {
            cancellation = signal;
            return active = execute(signal, resume);
          },
          exitApp: (value) {
            closed = true;
            result = value;
            backend.stop(terminal);
          },
          palette: Palette(!color),
        ),
      );
      await terminal.runEventLoop();
    });
  } finally {
    try {
      try {
        backend.stop(binding);
        backend.dispose();
        stdin.lineMode = lines;
        stdin.echoMode = echo;
      } finally {
        cancelActive();
        // The graph still owns its writer after the screen closes.
        if (!closed) {
          try {
            result ??= await active;
          } on Exception {
            if (!termination.requested && result == null) rethrow;
          }
        }
      }
    } finally {
      await termination.close();
    }
  }
  return (result: result, terminated: termination.requested);
}
