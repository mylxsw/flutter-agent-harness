import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'runtime.dart';
import 'workspace.dart';
import 'policy.dart';

String get isolationWarning =>
    'Warning: OS-level isolation is unavailable on ${Platform.operatingSystem}; run_command runs with only workspace and application-level guards.';
Json get isolation => {
  'available': false,
  'mechanism': 'none',
  'warning': isolationWarning,
};
Json get capabilities => {
  'platform': Platform.operatingSystem,
  'osIsolation': isolation,
  'processGroup': !Platform.isWindows,
  'cleanupMethod': Platform.isWindows ? 'taskkillTree' : 'processGroup',
  'fallback': Platform.isWindows ? null : 'descendantWalk',
  'gracefulStop': !Platform.isWindows,
  'exitCodeSource': Platform.isWindows ? 'Process.exitCode' : 'statusFile',
  'normalExitCleanup': !Platform.isWindows,
  'processIdentity': !Platform.isWindows,
  'resolveTerminate': !Platform.isWindows,
  'cancelSources': [
    if (!Platform.isWindows) ...['SIGINT', 'SIGTERM'],
    'cancel',
  ],
  'denyCaseFolding': Platform.isWindows || Platform.isMacOS,
};
final _inherited = RegExp(
  r'^(PATH|HOME|USER|LOGNAME|LANG|LC_.*|TERM|TZ|TMPDIR|TMP|TEMP|PUB_CACHE|DART_HOME|FLUTTER_ROOT|JAVA_HOME|ANDROID_HOME|ANDROID_SDK_ROOT|XDG_.*)$',
);
const _windows = {
  'SYSTEMROOT',
  'WINDIR',
  'COMSPEC',
  'PATHEXT',
  'USERPROFILE',
  'APPDATA',
  'LOCALAPPDATA',
  'PROGRAMDATA',
  'PROGRAMFILES',
  'PROGRAMFILES(X86)',
  'SYSTEMDRIVE',
  'NUMBER_OF_PROCESSORS',
  'PROCESSOR_ARCHITECTURE',
};

typedef CommandOutputFilter =
    Stream<List<int>> Function(Stream<List<int>> input);

class CommandTools {
  final CommandOutputFilter? filterOutput;
  final Workspace workspace;
  final Directory spool;
  final Set<String> blocklist, passEnv;
  final jobs = <String, _Job>{};
  CommandTools(
    this.workspace,
    this.spool, {
    this.filterOutput,
    this.blocklist = defaultBlocklist,
    this.passEnv = const {},
  });
  Map<String, String> get environment => Map.fromEntries(
    Platform.environment.entries.where(
      (e) =>
          passEnv.contains(e.key) ||
          _inherited.hasMatch(e.key.toUpperCase()) ||
          Platform.isWindows && _windows.contains(e.key.toUpperCase()),
    ),
  );
  Json resolve(Json input) {
    final name = input['executable'],
        args = input['args'] ?? [],
        cwd = input['cwd'] ?? '.',
        env = input['env'] ?? {};
    if (name is! String ||
        name.isEmpty ||
        name.contains('\x00') ||
        p.windows.rootPrefix(name).isNotEmpty ||
        name.contains(':') ||
        p.posix.isAbsolute(name))
      throw ToolFailure('invalidExecutable');
    if (args is! List ||
        args.any((x) => x is! String || x.contains('\x00')) ||
        env is! Map ||
        cwd is! String)
      throw ToolFailure('invalidArguments');
    String directory;
    try {
      directory = workspace.resolve(cwd);
      if (!Directory(directory).existsSync()) throw StateError('missing');
    } catch (_) {
      throw ToolFailure('outsideWorkspace');
    }
    for (final arg in args.cast<String>()) {
      final value =
          (arg.startsWith('--') && arg.contains('=')
                  ? arg.substring(arg.indexOf('=') + 1)
                  : arg)
              .replaceAll('\\', '/');
      final relative = p.posix.normalize(
        p.posix.join(workspace.relative(directory), value),
      );
      if (value.startsWith('~') ||
          p.windows.rootPrefix(value).isNotEmpty ||
          p.posix.isAbsolute(value) ||
          relative == '..' ||
          relative.startsWith('../'))
        throw ToolFailure('argumentEscapesWorkspace');
    }
    for (final key in env.keys) {
      if (!RegExp(r'^[a-zA-Z_][a-zA-Z0-9_]*$').hasMatch(key) ||
          env[key] is! String ||
          env[key].contains('\x00'))
        throw ToolFailure('invalidArguments');
      if (RegExp(
        r'^(PATH$|PATHEXT$|COMSPEC$|SHELL$|LD_|DYLD_)',
        caseSensitive: false,
      ).hasMatch(key))
        throw ToolFailure('blockedEnv');
    }
    final timeout = input['timeoutMs'] ?? 600000;
    if (timeout is! int ||
        timeout < 1000 ||
        timeout > 3600000 ||
        input.containsKey('background') && input['background'] is! bool)
      throw ToolFailure('invalidArguments');
    var blocked = blocklist.contains(
      p.basenameWithoutExtension(name).toLowerCase(),
    );
    final explicit = name.contains('/') || name.contains('\\');
    String? resolved;
    if (explicit) {
      try {
        resolved = workspace.resolve(name);
      } catch (_) {
        throw ToolFailure('invalidExecutable');
      }
    } else {
      final extensions = Platform.isWindows
          ? [
              '',
              ...(Platform.environment['PATHEXT'] ?? '.EXE;.COM;.BAT;.CMD')
                  .split(';'),
            ]
          : [''];
      for (final dir in (Platform.environment['PATH'] ?? '').split(
        Platform.isWindows ? ';' : ':',
      )) {
        for (final ext in extensions) {
          final f = File(p.join(dir, name + ext));
          if (f.existsSync()) {
            resolved = f.resolveSymbolicLinksSync();
            break;
          }
        }
        if (resolved != null) break;
      }
    }
    if (resolved != null &&
        blocklist.contains(p.basenameWithoutExtension(resolved).toLowerCase()))
      blocked = true;
    if (!blocked && (resolved == null || !File(resolved).existsSync()))
      throw ToolFailure('executableNotFound');
    final local = resolved != null && p.isWithin(workspace.root, resolved);
    final batch =
        Platform.isWindows &&
        ['.bat', '.cmd'].contains(p.extension(resolved ?? name).toLowerCase());
    if (batch &&
        [
          resolved!,
          ...args.cast<String>(),
        ].any((a) => RegExp(r'[&|<>^%!"\r\n()]').hasMatch(a)))
      throw ToolFailure('unsafeBatchArgument');
    return {
      'kind': 'command',
      'executable': name,
      'resolved': resolved,
      'argsPrefix': args,
      'cwd': workspace.relative(directory),
      'local': local,
      if (local)
        'executableSha256': sha256
            .convert(File(resolved).readAsBytesSync())
            .toString(),
      'blocked': blocked,
      'overrides': env.isNotEmpty,
      'batch': batch,
    };
  }

  Map<String, Tool> tools() {
    Tool command(
      String name,
      String description,
      List<String> names,
      List<String> required,
      String effect,
      Future<Json> Function(Json, ToolContext) start,
    ) {
      final schema = fields(names, required)..['description'] = description;
      for (final n in names) {
        final type = switch (n) {
          'args' => 'array',
          'env' => 'object',
          'timeoutMs' || 'offset' || 'limit' || 'waitMs' => 'integer',
          'background' => 'boolean',
          _ => 'string',
        };
        schema['properties'][n] = {
          'type': type,
          if (n == 'args') 'items': {'type': 'string'},
          if (n == 'env') 'additionalProperties': {'type': 'string'},
        };
      }
      return Tool(
        (_) => throw StateError('Requires an active turn'),
        start: start,
        schema: schema,
        meta: ToolMeta(
          name,
          '1.0.0',
          SideEffect.values.byName(effect),
          idempotent: effect == 'read',
          resourceKind: name == 'run_command' ? 'command' : 'job',
        ),
      );
    }

    return {
      'run_command': command(
        'run_command',
        'Run an executable with workspace guards',
        ['executable', 'args', 'env', 'cwd', 'timeoutMs', 'background'],
        ['executable'],
        'exec',
        run,
      ),
      'job_status': command(
        'job_status',
        'Inspect command output',
        ['jobId', 'waitMs', 'stream', 'offset', 'limit'],
        ['jobId'],
        'read',
        (a, _) async {
          final job = jobs[a['jobId']];
          if (job == null) throw ToolFailure('unknownJob');
          final wait = a['waitMs'] ?? 0;
          if (wait is! int || wait < 0 || wait > 60000)
            throw ToolFailure('invalidArguments');
          if (wait > 0)
            await Future.any([
              job.done,
              Future<void>.delayed(Duration(milliseconds: wait)),
            ]);
          return job.status(a);
        },
      ),
      'job_cancel': command(
        'job_cancel',
        'Cancel this turn\'s job',
        ['jobId'],
        ['jobId'],
        'exec',
        (a, _) async {
          final job = jobs[a['jobId']];
          if (job == null) throw ToolFailure('unknownJob');
          await job.stop('cancelled');
          return {'status': 'ok', 'job': job.status({})};
        },
      ),
    };
  }

  Future<Json> run(Json a, ToolContext ctx) async {
    final r = ctx.resource ?? resolve(a);
    if (r['blocked'] == true) throw ToolFailure('blocklisted');
    final id = newId(),
        dir = Directory(p.join(spool.path, id))..createSync(recursive: true);
    final job = _Job(id, dir, ctx, filterOutput);
    jobs[id] = job;
    await job.launch(
      r['resolved'],
      List<String>.from(r['argsPrefix']),
      workspace.resolve(r['cwd']),
      {...environment, ...Map<String, String>.from(a['env'] ?? {})},
      ctx.effectiveTimeoutMs ?? a['timeoutMs'] ?? 600000,
      a['background'] == true,
    );
    if (a['background'] == true) return {'status': 'running', 'jobId': id};
    return job.done;
  }

  Future<void> shutdown([String reason = 'turnEnded']) async {
    for (final job in jobs.values) await job.stop(reason);
  }
}

class _Capture {
  final File file;
  late final RandomAccessFile sink;
  int bytes = 0;
  List<int> tail = [];
  _Capture(this.file) {
    sink = file.openSync(mode: FileMode.write);
  }
  Future<void> drain(Stream<List<int>> stream) async {
    try {
      await for (final chunk in stream) {
        final keep = math.min(chunk.length, 8 * 1024 * 1024 - bytes);
        if (keep > 0) sink.writeFromSync(chunk, 0, keep);
        bytes += chunk.length;
        tail = [...tail, ...chunk];
        if (tail.length > 16384) tail = tail.sublist(tail.length - 16384);
      }
    } finally {
      sink.closeSync();
    }
  }
}

class _Job {
  final String id;
  final Directory dir;
  final ToolContext ctx;
  final elapsed = Stopwatch()..start();
  late Process process;
  int? group;
  bool started = false;
  late _Capture out, err;
  String? reason;
  Json? result;
  Future<void>? stopping;
  final _done = Completer<Json>();
  Future<Json> get done => _done.future;
  final CommandOutputFilter? filterOutput;
  _Job(this.id, this.dir, this.ctx, this.filterOutput);
  Future<void> launch(
    String exe,
    List<String> args,
    String cwd,
    Map<String, String> env,
    int timeout,
    bool background,
  ) async {
    final windows = Platform.isWindows,
        marker = File(p.join(dir.absolute.path, 'status'));
    out = _Capture(File(p.join(dir.path, 'stdout')));
    try {
      err = _Capture(File(p.join(dir.path, 'stderr')));
    } catch (_) {
      out.sink.closeSync();
      rethrow;
    }
    try {
      process = await Process.start(
        windows ? exe : '/bin/sh',
        windows
            ? args
            : [
                '-c',
                r'st=$1; shift; n=0; while [ ! -f "$st.ready" ]; do n=$((n+1)); [ "$n" -lt 100 ] || exit 125; /bin/sleep 0.05; done; "$@"; code=$?; printf %s "$code" > "$st.tmp" && /bin/mv "$st.tmp" "$st"',
                'harness-job',
                marker.path,
                exe,
                ...args,
              ],
        workingDirectory: cwd,
        environment: env,
        includeParentEnvironment: false,
        mode: windows
            ? ProcessStartMode.normal
            : ProcessStartMode.detachedWithStdio,
      );
    } catch (_) {
      out.sink.closeSync();
      err.sink.closeSync();
      rethrow;
    }
    started = true;
    unawaited(process.stdin.close());
    if (!windows) {
      final candidate = processGroup(process.pid), own = processGroup(pid);
      if (own != null && candidate != null && candidate > 1 && candidate != own)
        group = candidate;
      File('${marker.path}.ready').createSync();
    }
    ctx.emit('jobSpawned', {
      'jobId': id,
      'pid': process.pid,
      'processGroup': group,
      'background': background,
      'identity': {'statusPath': marker.path},
      'cleanupMethod': windows
          ? 'taskkillTree'
          : group != null
          ? 'processGroup'
          : 'descendantWalk',
    });
    Future<void> drain(_Capture capture, Stream<List<int>> pipe) async {
      try {
        await capture.drain(filterOutput?.call(pipe) ?? pipe);
      } catch (_) {
        reason = 'spoolWriteFailed';
        await (stopping ??= _cleanup());
      }
    }

    final drains = Future.wait([
      drain(out, process.stdout),
      drain(err, process.stderr),
    ]);
    final timer = Timer(
      Duration(milliseconds: timeout),
      () => stop('timedOut'),
    );
    final progress = Timer.periodic(const Duration(seconds: 1), (_) {
      if (elapsed.elapsedMilliseconds >= 2000)
        ctx.emit('jobProgress', {
          'jobId': id,
          'elapsedMs': elapsed.elapsedMilliseconds,
          'lastLine': _lastLine(out.tail),
          'stdoutBytes': out.bytes,
          'stderrBytes': err.bytes,
        });
    });
    ctx.cancellation.signal.then((_) => stop('cancelled'));
    Future<void> monitor() async {
      try {
        int? code;
        if (windows) {
          code = await process.exitCode;
        } else {
          while (!marker.existsSync() && reason == null) {
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
          if (marker.existsSync())
            code = int.tryParse(marker.readAsStringSync());
        }
        await (stopping ??= _cleanup());
        await drains;
        final state = reason ?? 'exited';
        result = {
          'jobId': id,
          'status': state == 'spoolWriteFailed' ? 'cancelled' : state,
          if (state == 'spoolWriteFailed') 'reason': state,
          'exitCode': code,
          'durationMs': elapsed.elapsedMilliseconds,
          'droppedBytes':
              math.max(0, out.bytes - 8388608) +
              math.max(0, err.bytes - 8388608),
          'cleanup': {
            'method': windows
                ? 'taskkillTree'
                : group != null
                ? 'processGroup'
                : 'descendantWalk',
            'remaining': remaining,
          },
        };
        ctx.emit('jobFinished', result!);
        final truncated = out.bytes > 16384 || err.bytes > 16384;
        _done.complete({
          ...result!,
          'status': state == 'exited'
              ? 'ok'
              : state == 'spoolWriteFailed'
              ? 'rejected'
              : state,
          'stdout': utf8.decode(out.tail, allowMalformed: true),
          'stderr': utf8.decode(err.tail, allowMalformed: true),
          'stdoutBytes': out.bytes,
          'stderrBytes': err.bytes,
          'stdoutTruncated': out.bytes > 16384,
          'stderrTruncated': err.bytes > 16384,
          if (truncated)
            'notice': [
              for (final stream in {'stdout': out, 'stderr': err}.entries)
                if (stream.value.bytes > 16384)
                  '${stream.key} truncated to the last 16384 of ${stream.value.bytes} bytes; call job_status with jobId, stream and offset to read more',
            ].join('\n'),
          if (truncated) 'outputRef': id,
          'droppedBytes':
              math.max(0, out.bytes - 8388608) +
              math.max(0, err.bytes - 8388608),
        });
      } catch (e, st) {
        _done.completeError(e, st);
      } finally {
        timer.cancel();
        progress.cancel();
      }
    }

    unawaited(monitor());
  }

  String _lastLine(List<int> bytes) {
    final lines = const LineSplitter().convert(
      utf8.decode(bytes, allowMalformed: true),
    );
    final line = lines.lastOrNull ?? '';
    return line.substring(0, math.min(200, line.length));
  }

  Object remaining = 'unknown';
  Future<void> _cleanup() async {
    if (Platform.isWindows) {
      if (reason != null)
        await Process.run(
          p.join(
            Platform.environment['SystemRoot']!,
            'System32',
            'taskkill.exe',
          ),
          ['/PID', '${process.pid}', '/T', '/F'],
        );
      return;
    }
    if (group != null) {
      remaining = await terminateGroup(group!);
    } else if (reason != null) {
      final rows = (await Process.run('/bin/ps', [
        '-A',
        '-o',
        'pid=,ppid=',
      ])).stdout.toString().trim().split('\n');
      final children = <int, List<int>>{};
      for (final line in rows) {
        final parts = line.trim().split(RegExp(r'\s+'));
        if (parts.length == 2)
          (children[int.parse(parts[1])] ??= []).add(int.parse(parts[0]));
      }
      void stopTree(int node) {
        for (final child in children[node] ?? <int>[]) stopTree(child);
        Process.killPid(node, ProcessSignal.sigkill);
      }

      stopTree(process.pid);
    }
  }

  Future<void> stop(String why) async {
    if (!started || _done.isCompleted) return;
    reason ??= why;
    await (stopping ??= _cleanup());
    await done;
  }

  Json status(Json a) {
    final stream = a['stream'];
    final data = <String, dynamic>{};
    if (stream != null) {
      if (!['stdout', 'stderr'].contains(stream))
        throw ToolFailure('invalidArguments');
      final offset = a['offset'] ?? 0, limit = a['limit'] ?? 65536;
      if (offset is! int ||
          offset < 0 ||
          limit is! int ||
          limit < 1 ||
          limit > 65536)
        throw ToolFailure('invalidArguments');
      final f = (stream == 'stdout' ? out : err).file.openSync();
      try {
        f.setPositionSync(offset);
        final bytes = f.readSync(limit);
        data.addAll({
          'data': utf8.decode(bytes, allowMalformed: true),
          'offset': offset,
          'nextOffset': offset + bytes.length,
          'eof': offset + bytes.length >= f.lengthSync(),
        });
      } finally {
        f.closeSync();
      }
    }
    return {
      'jobId': id,
      'status': 'running',
      ...?result,
      'stdoutBytes': out.bytes,
      'stderrBytes': err.bytes,
      ...data,
    };
  }
}

int? processGroup(int processId) {
  final r = Process.runSync('/bin/ps', ['-o', 'pgid=', '-p', '$processId']);
  return int.tryParse(r.stdout.toString().trim());
}

/// Signals only a verified group that is distinct from the harness.
Future<Object> terminateGroup(int group) async {
  final own = processGroup(pid);
  if (group <= 1 || own == null || own == group)
    throw StateError('Unsafe process group');
  Future<int> remaining() async {
    final rows = await Process.run('/bin/ps', ['-A', '-o', 'pgid=,stat=']);
    if (rows.exitCode != 0) throw StateError('Could not verify process group');
    return const LineSplitter().convert(rows.stdout.toString()).where((line) {
      final parts = line.trim().split(RegExp(r'\s+'));
      return parts.length == 2 &&
          parts[0] == '$group' &&
          !parts[1].startsWith('Z');
    }).length;
  }

  for (final signal in [ProcessSignal.sigterm, ProcessSignal.sigkill]) {
    if (await remaining() == 0) return 0;
    Process.killPid(-group, signal);
    final deadline = DateTime.now().add(const Duration(seconds: 2));
    do {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      if (await remaining() == 0) return 0;
    } while (DateTime.now().isBefore(deadline));
  }
  return remaining();
}

Json commandObservation(Json? spawn) {
  if (spawn == null)
    return {'reconciliation': 'commandUnknown', 'processAlive': 'unknown'};
  if (Platform.isWindows)
    return {'reconciliation': 'commandUnknown', 'processAlive': 'unverifiable'};
  final marker = spawn['identity']?['statusPath'];
  final probe = Process.runSync('/bin/ps', [
    '-ww',
    '-o',
    'args=',
    '-p',
    spawn['pid'].toString(),
  ]);
  final alive =
      marker is String &&
      probe.exitCode == 0 &&
      probe.stdout.toString().contains(marker);
  return {'reconciliation': 'commandUnknown', 'processAlive': alive};
}
