import 'dart:io';
import 'package:path/path.dart' as path;
import 'package:nocterm/nocterm.dart';
import '../app/controller.dart';
import '../app/host.dart' show IoTerminal;
import 'app.dart';
import '../app/conversation.dart';

class _Backend extends StdioBackend {
  final IoTerminal? host;
  _Backend(this.host);
  // Keep POSIX stdin open while raw mode is restored. Plain fallback can
  // subscribe to the same byte stream after a failed initialization.
  late final Stream<List<int>>? _input = !Platform.isWindows && host != null
      ? host!.bytes
      : super.inputStream?.asBroadcastStream();
  @override
  Stream<List<int>>? get inputStream => _input;
  bool restored = false;
  @override
  void writeRaw(String data) {
    if (!restored) super.writeRaw(data);
  }
}

class _HarnessTerminal extends Terminal {
  _HarnessTerminal(super.backend);
  // Paste stays inside the composer instead of sending OSC 52 to the host.
  @override
  void writeClipboardCopy(String text) {}
  bool left = false;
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

class TuiUnavailable implements Exception {}

Future<int> runTui(AgentController agent) async {
  final ui = ConversationScreen(agent);
  agent.view = ui;
  agent.initialize();
  ui.replay();
  final host = agent.config.host.terminal;
  final backend = _Backend(host is IoTerminal ? host : null);
  TerminalBinding? binding;
  bool? echo, lines;
  bool firstFrame = false;
  var code = 0;
  try {
    echo = stdin.echoMode;
    lines = stdin.lineMode;
    final terminal = TerminalBinding(_HarnessTerminal(backend));
    binding = terminal;
    terminal.initialize();
    terminal.addPostFrameCallback((_) {
      firstFrame = true;
    });
    terminal.attachRootComponent(
      HarnessApp(ui, (result) {
        code = result;
        terminal.shutdown();
        backend.restored = true;
      }, animate: true),
    );
    await terminal.runEventLoop();
  } catch (_) {
    if (!firstFrame) throw TuiUnavailable();
    rethrow;
  } finally {
    binding?.shutdown();
    backend.dispose();
    if (lines != null) stdin.lineMode = lines;
    if (echo != null) stdin.echoMode = echo;
  }
  final session = agent.session;
  final (incoming, outgoing) = agent.usage();
  final summary = session == null
      ? 'Bye.'
      : 'Session ${path.basename(session.directory.path).substring(0, 8)} saved (${session.transcript.starts.length} turns, ${incoming + outgoing} tokens). Resume with: harness --resume';
  agent.config.host.terminal.write('${ui.clean(summary)}\n');
  return code;
}
