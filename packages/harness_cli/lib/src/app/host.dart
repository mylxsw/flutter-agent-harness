import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'providers.dart';

abstract interface class Terminal {
  bool get inputIsTerminal;
  bool get outputIsTerminal;
  bool get supportsAnsi;
  Stream<String> get lines;
  Stream<void> get interrupts;
  void write(String text);
  void writeError(String text);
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
  @override
  Stream<String> get lines => bytes
      .transform(
        Platform.isWindows && stdin.hasTerminal
            ? systemEncoding.decoder
            : utf8.decoder,
      )
      .transform(const LineSplitter());
  @override
  Stream<void> get interrupts {
    final subscriptions = <StreamSubscription>[];
    late StreamController<void> controller;
    controller = StreamController<void>(
      onListen: () {
        try {
          for (final signal in [
            ProcessSignal.sigint,
            if (!Platform.isWindows) ProcessSignal.sigterm,
          ]) {
            subscriptions.add(
              signal.watch().listen((_) => controller.add(null)),
            );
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

/// Runs [body] with the terminal's echo off, for a prompt where a key may
/// be pasted by mistake. Echo is turned off before anything is written for
/// the prompt, so text pasted as soon as it appears is not echoed, and it
/// is restored however the read ends: an answer, end of input, Ctrl+C
/// ([onInterrupt] then cancels the read) or SIGTERM. [body] learns whether
/// input is hidden; piped input is left exactly as it is.
Future<T> withoutEcho<T>(
  Terminal terminal,
  Future<T> Function(bool hidden) body, {
  void Function()? onInterrupt,
}) async {
  if (terminal is! IoTerminal || !stdin.hasTerminal) return body(false);
  bool was;
  try {
    was = stdin.echoMode;
    stdin.echoMode = false;
  } on Object {
    return body(false);
  }
  void restore() {
    try {
      stdin.echoMode = was;
    } on Object {
      // The terminal went away; nothing left to restore.
    }
  }

  final signals = <StreamSubscription<ProcessSignal>>[];
  try {
    signals.add(
      ProcessSignal.sigint.watch().listen((_) {
        restore();
        onInterrupt?.call();
      }),
    );
    if (!Platform.isWindows)
      signals.add(
        ProcessSignal.sigterm.watch().listen((_) {
          restore();
          exit(143);
        }),
      );
  } on SignalException {
    // Without signal handling the default action still ends the process.
  }
  try {
    return await body(true);
  } finally {
    for (final s in signals) {
      await s.cancel();
    }
    restore();
  }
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

// Collect lines while a turn runs. An authorization prompt starts a fresh
// input window and can never consume a previously queued response.
class Input {
  final List<String> queue = [];
  Completer<String?>? waiting;
  bool closed = false;
  late final StreamSubscription<String> subscription;
  Input(Stream<String> lines) {
    subscription = lines.listen(
      (line) {
        final next = waiting;
        if (next == null) {
          queue.add(line);
        } else {
          waiting = null;
          next.complete(line);
        }
      },
      onDone: close,
      onError: (Object _) => close(),
    );
  }
  void interrupt() {
    final next = waiting;
    waiting = null;
    next?.complete(null);
  }

  void close() {
    closed = true;
    interrupt();
  }

  Future<String?> next() {
    if (queue.isNotEmpty) return Future.value(queue.removeAt(0));
    if (closed) return Future.value(null);
    waiting = Completer<String?>();
    return waiting!.future;
  }
}
