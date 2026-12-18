import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'providers.dart';
import 'text_width.dart';

abstract interface class Terminal {
  bool get inputIsTerminal;
  bool get outputIsTerminal;
  bool get supportsAnsi;
  Stream<String> get lines;
  Stream<void> get interrupts;
  void write(String text);
  void writeError(String text);
}

final _interruptStreams = Expando<Stream<void>>();

extension TerminalInterrupts on Terminal {
  /// Subscribe per command. A host may return the same single-subscription
  /// source for its entire lifetime. Share that source and drop idle signals.
  Stream<void> get interruptEvents {
    if (_interruptStreams[this] case final shared?) return shared;
    final source = interrupts;
    return source.isBroadcast
        ? source
        : _interruptStreams[this] = source.asBroadcastStream();
  }
}

class IoTerminal implements Terminal {
  StreamSubscription<List<int>>? _stdin;
  late final StreamController<List<int>> _bytes =
      StreamController<List<int>>.broadcast(
        onListen: () => _stdin ??= stdin.listen(
          _bytes.add,
          onError: _bytes.addError,
          onDone: _bytes.close,
        ),
      );
  Stream<List<int>> get bytes => _bytes.stream;

  /// Stops reading stdin so a child process (an editor) owns the keyboard.
  void pauseInput() => _stdin?.pause();
  void resumeInput() => _stdin?.resume();
  @override
  bool get outputIsTerminal => stdout.hasTerminal;
  @override
  bool get supportsAnsi => stdout.hasTerminal && stdout.supportsAnsiEscapes;
  @override
  bool get inputIsTerminal => stdin.hasTerminal;

  /// Decoded input as it arrives, not split into lines.
  Stream<String> get text => bytes.transform(
    Platform.isWindows && stdin.hasTerminal
        ? systemEncoding.decoder
        : utf8.decoder,
  );
  @override
  Stream<String> get lines => bytes
      .transform(
        Platform.isWindows && stdin.hasTerminal
            ? systemEncoding.decoder
            : utf8.decoder,
      )
      .transform(const LineSplitter());
  @override
  Stream<void> get interrupts => Stream<void>.multi((listener) {
    final subscription = signals.listen(
      (_) => listener.addSync(null),
      onError: listener.addErrorSync,
      onDone: listener.closeSync,
    );
    listener.onCancel = subscription.cancel;
  }, isBroadcast: true);

  Stream<ProcessSignal> get signals {
    final subscriptions = <StreamSubscription<ProcessSignal>>[];
    late StreamController<ProcessSignal> controller;
    controller = StreamController<ProcessSignal>(
      onListen: () {
        try {
          for (final signal in [
            ProcessSignal.sigint,
            if (!Platform.isWindows) ProcessSignal.sigterm,
          ]) {
            subscriptions.add(signal.watch().listen(controller.add));
          }
        } on SignalException {
          writeError('Interrupt handling unavailable. Use /exit to quit.\n');
        }
      },
      onCancel: () async {
        for (final sub in subscriptions) {
          await sub.cancel();
        }
      },
    );
    return controller.stream;
  }

  @override
  void write(String text) => stdout.write(text);
  @override
  void writeError(String text) => stderr.write(text);
}

class HarnessHost {
  final Terminal terminal;
  final String os;
  final Map<String, String> environment;
  final Directory cwd;
  final ClientFactory clients;
  HarnessHost(
    this.terminal,
    this.os,
    this.environment,
    this.cwd, {
    this.clients = const ClientFactory(),
  });
  factory HarnessHost.io() => HarnessHost(
    IoTerminal(),
    Platform.operatingSystem,
    Platform.environment,
    Directory.current,
  );
}

/// How [Input] puts a real terminal into raw mode and echoes for itself.
abstract interface class TerminalModes {
  /// Raw mode on (no echo, no line editing) or back to how it was. While
  /// on, Ctrl+C calls [onInterrupt] instead of ending the process.
  void raw(bool on, {void Function()? onInterrupt});
  void write(String text);
}

class IoTerminalModes implements TerminalModes {
  final void Function(String) echo;
  IoTerminalModes({void Function(String)? echo}) : echo = echo ?? stdout.write;

  bool? _echo, _lines;
  final _signals = <StreamSubscription<ProcessSignal>>[];
  @override
  void raw(bool on, {void Function()? onInterrupt}) {
    if (on) {
      _echo = stdin.echoMode;
      _lines = stdin.lineMode;
      stdin.echoMode = false;
      stdin.lineMode = false;
      try {
        _signals.add(
          ProcessSignal.sigint.watch().listen((_) => onInterrupt?.call()),
        );
      } on SignalException {
        // The default action still ends the process.
      }
    } else {
      for (final s in _signals) {
        unawaited(s.cancel());
      }
      _signals.clear();
      _restore();
    }
  }

  void _restore() {
    try {
      if (_lines != null) stdin.lineMode = _lines!;
      if (_echo != null) stdin.echoMode = _echo!;
    } on Object {
      // The terminal went away; nothing left to restore.
    }
  }

  @override
  void write(String text) => echo(text);
}

// Collect lines while a turn runs. An authorization prompt starts a fresh
// input window and can never consume a previously queued response.
//
// On a real terminal, setup prompts read in raw mode inside a [session]:
// the program echoes each key itself, so text that arrives early (a name
// and a key pasted together) is shown only by the prompt that reads it,
// and a [read] with `mask` shows dots. Piped input is read as lines.
class Input {
  final List<String> queue = [];
  Completer<String?>? waiting;
  bool closed = false;
  final _ended = Completer<void>();
  Future<void> get ended => _ended.future;
  late final StreamSubscription<String> subscription;
  final TerminalModes? modes;
  String _pending = '';
  int _sessions = 0;
  _LineEdit? _edit;
  Timer? _escapeTimer;

  Input(Stream<String> lines) : modes = null {
    subscription = lines.listen(
      _deliver,
      onDone: close,
      onError: (Object _) => close(),
    );
  }

  /// Input from [chunks] of decoded text, with [modes] for raw reading.
  Input.chunks(Stream<String> chunks, TerminalModes this.modes) {
    subscription = chunks.listen(
      (chunk) {
        _pending += chunk;
        _pump();
      },
      onDone: close,
      onError: (Object _) => close(),
    );
  }

  /// Raw-capable input on a real terminal, lines otherwise.
  factory Input.of(Terminal terminal, {bool echoToError = false}) =>
      terminal is IoTerminal && stdin.hasTerminal
      ? Input.chunks(
          terminal.text,
          IoTerminalModes(echo: echoToError ? terminal.writeError : null),
        )
      : Input(terminal.lines);

  void _deliver(String line) {
    final next = waiting;
    if (next == null) {
      queue.add(line);
    } else {
      waiting = null;
      next.complete(line);
    }
  }

  void _pump() {
    if (_sessions > 0) {
      // Held, unechoed, until a prompt reads it.
      final edit = _edit;
      if (edit == null) return;
      _escapeTimer?.cancel();
      _pending = edit.take(_pending, modes!.write);
      if (edit.result.isCompleted) {
        _edit = null;
      } else if (edit.waitingForEscape) {
        // Escape also starts the arrow key sequences. Wait briefly for the
        // rest of the sequence before treating it as a cancel key.
        _escapeTimer = Timer(const Duration(milliseconds: 50), interrupt);
      }
      return;
    }
    // The terminal's own line editing already echoed this.
    while (true) {
      final i = _pending.indexOf('\n');
      if (i < 0) break;
      var line = _pending.substring(0, i);
      if (line.endsWith('\r')) line = line.substring(0, line.length - 1);
      _pending = _pending.substring(i + 1);
      _deliver(line);
    }
  }

  /// Keeps a real terminal in raw mode around [body], so nothing typed
  /// between prompts is echoed by the terminal. Restored however it ends.
  Future<T> session<T>(Future<T> Function() body) async {
    final m = modes;
    if (m == null) return body();
    if (_sessions++ == 0) m.raw(true, onInterrupt: interrupt);
    try {
      return await body();
    } finally {
      if (--_sessions == 0) {
        m.raw(false);
        _pump();
      }
    }
  }

  /// One line for a prompt. With [mask], each key shows as a dot.
  /// With [onMove], up/down send -1/+1 on an empty line, and Esc cancels.
  Future<String?> read({bool mask = false, void Function(int)? onMove}) {
    if (modes == null) return next();
    if (queue.isNotEmpty) return Future.value(queue.removeAt(0));
    if (closed) return Future.value(null);
    return session(() {
      final edit = _edit = _LineEdit(mask, onMove);
      _pump();
      return edit.result.future;
    });
  }

  bool discardPending() {
    final discarded = queue.isNotEmpty || _pending.isNotEmpty;
    queue.clear();
    _pending = '';
    return discarded;
  }

  /// Interactive approvals start with a fresh input window. Piped commands
  /// can still explicitly supply one answer per prompt.
  Future<bool> approveOnce(Terminal terminal, String prompt) async {
    if (terminal.inputIsTerminal) {
      interrupt();
      discardPending();
    }
    terminal.writeError(prompt);
    final answer = (await read())?.trim().toLowerCase();
    return answer == 'y' || answer == 'yes';
  }

  void interrupt() {
    _escapeTimer?.cancel();
    final next = waiting;
    waiting = null;
    next?.complete(null);
    final edit = _edit;
    _edit = null;
    if (edit != null && !edit.result.isCompleted) {
      modes?.write('\n');
      edit.result.complete(null);
    }
  }

  void close() {
    closed = true;
    if (!_ended.isCompleted) _ended.complete();
    interrupt();
  }

  Future<String?> next() {
    if (queue.isNotEmpty) return Future.value(queue.removeAt(0));
    if (closed) return Future.value(null);
    waiting = Completer<String?>();
    return waiting!.future;
  }
}

/// A line being typed in raw mode: printable keys, Backspace, Ctrl+U,
/// Enter, and Ctrl+D or Ctrl+C on an empty line. Escape sequences (arrow
/// keys, paste markers) are skipped unless the picker handles arrows and Esc.
class _LineEdit {
  final bool mask;
  final void Function(int)? onMove;
  final chars = <String>[];
  final result = Completer<String?>();
  int _escape = 0;
  _LineEdit(this.mask, this.onMove);

  bool get waitingForEscape => onMove != null && _escape == 1;

  /// Consumes [text] up to the end of the line; returns the rest.
  String take(String text, void Function(String) write) {
    final runes = text.runes.toList();
    var i = 0;
    void erase(String ch) {
      final w = mask ? 1 : cells(ch).clamp(1, 2);
      write('${'\b' * w}${' ' * w}${'\b' * w}');
    }

    for (; i < runes.length && !result.isCompleted; i++) {
      final r = runes[i];
      if (_escape == 1) {
        _escape = r == 0x5b ? 2 : (r == 0x4f ? 3 : 0);
        if (_escape == 0 && onMove != null) {
          write('\n');
          result.complete(null);
          break;
        }
        continue;
      }
      if (_escape == 2 || _escape == 3) {
        if (_escape == 3 || r >= 0x40 && r <= 0x7e) {
          _escape = 0;
          if (chars.isEmpty && onMove != null && (r == 0x41 || r == 0x42)) {
            onMove!(r == 0x41 ? -1 : 1);
          }
        }
        continue;
      }
      switch (r) {
        case 0x1b:
          _escape = 1;
        case 0x0d || 0x0a:
          if (r == 0x0d && i + 1 < runes.length && runes[i + 1] == 0x0a) i++;
          write('\n');
          result.complete(chars.join());
        case 0x7f || 0x08:
          if (chars.isNotEmpty) erase(chars.removeLast());
        case 0x15:
          while (chars.isNotEmpty) {
            erase(chars.removeLast());
          }
        case 0x03 || 0x04:
          if (r == 0x03 || chars.isEmpty) {
            write('\n');
            result.complete(null);
          }
        default:
          if (r < 0x20 || (r >= 0x80 && r < 0xa0)) continue;
          final ch = String.fromCharCode(r);
          chars.add(ch);
          write(mask ? '•' : ch);
      }
    }
    return String.fromCharCodes(runes.sublist(i));
  }
}
