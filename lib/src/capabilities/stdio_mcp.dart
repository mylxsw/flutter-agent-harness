import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import '../../command.dart';
import '../../runtime.dart';
import 'mcp_transport.dart';

class StdioMcpTransport extends McpTransport {
  final Process _process;
  final int? _group;
  late final StreamSubscription<void> _stdout, _stderr;
  final _outputEnded = Completer<void>();
  final _diagnostics = Queue<String>();
  List<String> get stderrTail => List.unmodifiable(_diagnostics);

  StdioMcpTransport._(this._process, this._group, List<String> secrets) {
    unawaited(_process.stdin.done.then<void>((_) {}, onError: (Object _) {}));
    _stdout = _lines(_process.stdout, mcpFrameLimit)
        .map<void>((line) {
          final message = jsonDecode(utf8.decode(line));
          if (message is! Json) throw ToolFailure('mcpInvalidResponse');
          receive(message, line.length);
        })
        .listen(
          null,
          cancelOnError: true,
          onError: (Object e) => disconnect(
            e is ToolFailure ? e : ToolFailure('mcpInvalidResponse'),
          ),
          onDone: () {
            _outputEnded.complete();
            disconnect();
          },
        );
    _stderr = _lines(_process.stderr, 2048, discardOversize: true)
        .map<void>((bytes) {
          var line = utf8.decode(bytes, allowMalformed: true);
          for (final secret in secrets.where((s) => s.isNotEmpty)) {
            line = line.replaceAll(secret, '[redacted]');
          }
          // Diagnostics with credential-shaped fields can contain other credentials.
          if (RegExp(
            r'authorization|token|password|secret|api.key|bearer|cookie',
            caseSensitive: false,
          ).hasMatch(line)) {
            line = '[redacted]';
          }
          if (_diagnostics.length == 16) _diagnostics.removeFirst();
          _diagnostics.add(line);
        })
        .listen(null, onError: (Object _) {});
  }

  static Future<StdioMcpTransport> open(
    String executable,
    List<String> args,
    String cwd,
    Map<String, String> environment,
    List<String> secrets,
  ) async {
    final process = await Process.start(
      executable,
      args,
      workingDirectory: cwd,
      environment: environment,
      includeParentEnvironment: false,
      mode: Platform.isWindows
          ? ProcessStartMode.normal
          : ProcessStartMode.detachedWithStdio,
    );
    int? group;
    if (!Platform.isWindows) {
      try {
        group = processGroup(process.pid);
      } on ProcessException {
        // The process handle is still available for cleanup.
      }
    }
    return StdioMcpTransport._(process, group, secrets);
  }

  @override
  Future<void> send(Json message) async {
    if (closed) throw ToolFailure('mcpDisconnected');
    _process.stdin.writeln(jsonEncode(message));
    await _process.stdin.flush();
  }

  @override
  Future<void> close() async {
    disconnect();
    unawaited(
      _process.stdin.close().then<void>((_) {}, onError: (Object _) {}),
    );
    try {
      // Give a cooperative child a chance to exit on EOF before signalling.
      await _outputEnded.future.timeout(
        const Duration(milliseconds: 200),
        onTimeout: () {},
      );
      if (_group != null && _group == _process.pid) {
        await terminateGroup(_group);
      } else if (Platform.isWindows &&
          Platform.environment['SystemRoot'] != null) {
        final root = Platform.environment['SystemRoot']!;
        await Process.run('$root\\System32\\taskkill.exe', [
          '/PID',
          '${_process.pid}',
          '/T',
          '/F',
        ]).timeout(const Duration(seconds: 2));
      }
    } catch (_) {
      // Fall back to the process handle if group inspection is unavailable.
    } finally {
      _process.kill(
        Platform.isWindows ? ProcessSignal.sigterm : ProcessSignal.sigkill,
      );
      await _stdout.cancel();
      await _stderr.cancel();
    }
  }
}

Stream<List<int>> _lines(
  Stream<List<int>> bytes,
  int limit, {
  bool discardOversize = false,
}) async* {
  var line = <int>[], discard = false;
  await for (final chunk in bytes) {
    for (final byte in chunk) {
      if (byte == 10) {
        if (!discard) yield line;
        line = [];
        discard = false;
      } else if (line.length < limit) {
        line.add(byte);
      } else if (discardOversize) {
        discard = true;
      } else {
        throw ToolFailure('mcpMessageTooLarge');
      }
    }
  }
  if (line.isNotEmpty && !discardOversize)
    throw ToolFailure('mcpInvalidResponse');
}
