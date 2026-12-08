import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'runtime.dart';
import 'workspace.dart';
import 'policy.dart';
import 'sandbox.dart';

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
final _environmentName = RegExp(r'^[a-zA-Z_][a-zA-Z0-9_]*');
bool _validEnvironmentName(String name) =>
    _environmentName.matchAsPrefix(name)?.end == name.length;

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

bool isCommandTool(Object? name) =>
    name == 'run_command' || name == 'run_shell';

typedef JobEventSink =
    void Function(ToolContext context, String type, Json data);

typedef CommandOutputFilter =
    Stream<List<int>> Function(Stream<List<int>> input);

class CommandJobs {
  final _jobs = <String, _Job>{};

  bool owns(Object? id) => _jobs[id]?.started == true;

  bool get hasRunningJobs => _jobs.values.any((job) => !job._done.isCompleted);

  Future<void> shutdown([String reason = 'sessionClosed']) async {
    await Future.wait([
      for (final job in _jobs.values.toList()) job.stop(reason),
    ]);
  }
}

class CommandTools {
  final CommandOutputFilter? filterOutput;
  final Workspace workspace;
  final Directory spool;
  final Set<String> blocklist, passEnv;
  final CommandJobs sessionJobs;
  Map<String, _Job> get jobs => sessionJobs._jobs;
  final JobEventSink? recordBackgroundEvent;
  final Iterable<String> privatePaths;
  final SandboxVerification? _sandboxOverride;
  late final SandboxVerification sandbox =
      _sandboxOverride ??
      SandboxVerification.detect(
        SandboxPolicy(
          workspace.root,
          privatePaths: [spool.path, ...privatePaths],
        ),
      );
  CommandTools(
    this.workspace,
    this.spool, {
    this.filterOutput,
    this.recordBackgroundEvent,
    this.privatePaths = const [],
    SandboxVerification? sandbox,
    CommandJobs? sessionJobs,
    this.blocklist = defaultBlocklist,
    this.passEnv = const {},
  }) : _sandboxOverride = sandbox,
       sessionJobs = sessionJobs ?? CommandJobs();
  Map<String, String> get environment => Map.fromEntries(
    Platform.environment.entries.where(
      (e) =>
          passEnv.contains(e.key) ||
          _inherited.hasMatch(e.key.toUpperCase()) ||
          Platform.isWindows && _windows.contains(e.key.toUpperCase()),
    ),
  );
  Json resolve(Json input, {bool useSandbox = true}) {
    final verified = useSandbox && sandbox.verified;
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
    if (!verified) _guardArguments(args.cast<String>(), directory);
    for (final key in env.keys) {
      if (key is! String ||
          !_validEnvironmentName(key) ||
          env[key] is! String ||
          env[key].contains('\x00'))
        throw ToolFailure('invalidArguments');
      if (RegExp(
        r'^(PATH$|PATHEXT$|COMSPEC$|SHELL$|LD_|DYLD_)',
        caseSensitive: false,
      ).hasMatch(key))
        throw ToolFailure('blockedEnv');
    }
    _validateExecutionOptions(input);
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
      'isolation': verified ? sandbox.backend.mechanism : 'none',
      if (verified) 'sandboxMode': sandbox.policy.mode.name,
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

  void _guardArguments(Iterable<String> args, String directory) {
    for (final arg in args) {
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
  }

  void _validateExecutionOptions(Json input) {
    final timeout = input['timeoutMs'] ?? 600000;
    if (timeout is! int ||
        timeout < 1000 ||
        timeout > 3600000 ||
        input.containsKey('background') && input['background'] is! bool ||
        input.containsKey('network') && input['network'] is! bool) {
      throw ToolFailure('invalidArguments');
    }
  }

  Json resolveShell(Json input) {
    final command = input['command'], cwd = input['cwd'] ?? '.';
    if (command is! String ||
        command.trim().isEmpty ||
        command.contains('\x00') ||
        cwd is! String ||
        cwd.contains('\x00')) {
      throw ToolFailure('invalidArguments');
    }
    _validateExecutionOptions(input);
    final String directory;
    if (sandbox.verified) {
      try {
        directory = Directory(
          p.join(workspace.root, cwd),
        ).resolveSymbolicLinksSync();
        if (!Directory(directory).existsSync()) throw StateError('missing');
      } catch (_) {
        throw ToolFailure('invalidWorkingDirectory');
      }
    } else {
      try {
        directory = workspace.resolve(cwd);
        if (!Directory(directory).existsSync()) throw StateError('missing');
      } catch (_) {
        throw ToolFailure('outsideWorkspace');
      }
      final words = _fallbackShellWords(command);
      _guardArguments(words, directory);
      for (final word in words) {
        final value = word.startsWith('--') && word.contains('=')
            ? word.substring(word.indexOf('=') + 1)
            : word;
        try {
          workspace.resolve(
            p.posix.normalize(
              p.posix.join(workspace.relative(directory), value),
            ),
          );
        } catch (_) {
          throw ToolFailure('argumentEscapesWorkspace');
        }
      }
    }
    final outside =
        !p.equals(directory, workspace.root) &&
        !p.isWithin(workspace.root, directory);
    return {
      'kind': 'shell',
      'command': command,
      'cwd': outside ? directory : workspace.relative(directory),
      'outsideWorkspace': outside,
      'network': input['network'] == true,
      'sandbox': sandbox.verified,
      if (sandbox.policy.mode == SandboxMode.dangerFullAccess)
        'unsandboxedByRequest': true,
      'isolation': sandbox.backend.mechanism,
    };
  }

  // Inspect whole operator tokens before applying the workspace path guards
  // to literal words and file targets.
  List<String> _fallbackShellWords(String command) {
    final words = <String>[];
    var hasCommand = false, wantsTarget = false;
    for (final match in RegExp(r'[^ |<>]+|[|<>]+').allMatches(command)) {
      final token = match[0]!;
      if (token == '|') {
        if (!hasCommand || wantsTarget) {
          throw ToolFailure('unsupportedFallbackShellSyntax');
        }
        hasCommand = false;
      } else if (const {'<', '>', '>>'}.contains(token)) {
        if (!hasCommand || wantsTarget || Platform.isWindows && token == '<') {
          throw ToolFailure('unsupportedFallbackShellSyntax');
        }
        wantsTarget = true;
      } else {
        if (RegExp(r'[^a-zA-Z0-9_./,+=@%-]').hasMatch(token) ||
            !hasCommand &&
                RegExp(r'^[a-zA-Z_][a-zA-Z0-9_]*=').hasMatch(token) ||
            Platform.isWindows && token.startsWith('@')) {
          throw ToolFailure('unsupportedFallbackShellSyntax');
        }
        hasCommand = true;
        wantsTarget = false;
        words.add(token);
      }
    }
    if (!hasCommand || wantsTarget) {
      throw ToolFailure('unsupportedFallbackShellSyntax');
    }
    return words;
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
          'background' || 'network' => 'boolean',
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
          resourceKind: switch (name) {
            'run_command' => 'command',
            'run_shell' => 'shell',
            _ => 'job',
          },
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
      'run_shell': command(
        'run_shell',
        'Run a shell command with pipes and redirection. Network defaults off; '
            'network access and a working directory outside the workspace require confirmation.',
        ['command', 'cwd', 'timeoutMs', 'background', 'network'],
        ['command'],
        'exec',
        runShell,
      ),
      'job_list': command(
        'job_list',
        'List jobs in this session',
        [],
        [],
        'read',
        (_, _) async => {
          'status': 'ok',
          'jobs': [for (final job in jobs.values) job.status({})],
        },
      ),
      'job_status': command(
        'job_status',
        'Inspect command output',
        ['jobId', 'waitMs', 'stream', 'offset', 'limit'],
        ['jobId'],
        'read',
        (a, context) async {
          final job = jobs[a['jobId']];
          if (job == null) throw ToolFailure('unknownJob');
          final wait = a['waitMs'] ?? 0;
          if (wait is! int || wait < 0 || wait > 60000)
            throw ToolFailure('invalidArguments');
          if (wait > 0) {
            final elapsed = Completer<void>();
            final timer = Timer(Duration(milliseconds: wait), elapsed.complete);
            try {
              await Future.any([
                job.done,
                elapsed.future,
                context.cancellation.signal,
              ]);
            } finally {
              timer.cancel();
            }
          }
          return job.status(a);
        },
      ),
      'job_cancel': command(
        'job_cancel',
        'Cancel a job in this session',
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
    return _run(
      a,
      ctx,
      r['resolved'],
      List<String>.from(r['argsPrefix']),
      workspace.resolve(r['cwd']),
      Map<String, String>.from(a['env'] ?? {}),
    );
  }

  Future<Json> runShell(Json a, ToolContext ctx) {
    final r = ctx.resource ?? resolveShell(a);
    final bash = File('/bin/bash').existsSync();
    final executable = Platform.isWindows
        ? p.join(
            Platform.environment['SystemRoot'] ?? r'C:\Windows',
            'System32',
            'WindowsPowerShell',
            'v1.0',
            'powershell.exe',
          )
        : bash
        ? '/bin/bash'
        : '/bin/sh';
    return _run(
      a,
      ctx,
      executable,
      Platform.isWindows
          ? ['-NoProfile', '-Command', r['command']]
          : [bash ? '-lc' : '-c', r['command']],
      r['outsideWorkspace'] == true ? r['cwd'] : workspace.resolve(r['cwd']),
      const {},
      network: r['network'] == true,
    );
  }

  Future<Json> _run(
    Json a,
    ToolContext ctx,
    String executable,
    List<String> arguments,
    String cwd,
    Map<String, String> overrides, {
    bool network = false,
  }) async {
    // On POSIX this shell runs inside the sandbox (when available) and
    // reads the command environment from a private pipe. No values become
    // launcher environment variables or process arguments.
    final launch = sandbox.backend.wrap(
      sandbox.policy.withNetwork(network),
      Platform.isWindows ? executable : '/bin/sh',
      Platform.isWindows
          ? arguments
          : [
              '-c',
              r'. /dev/stdin && exec "$@"',
              'harness-env',
              executable,
              ...arguments,
            ],
    );
    final id = newId(),
        dir = Directory(p.join(spool.path, id))..createSync(recursive: true);
    final background = a['background'] == true;
    final job = _Job(id, dir, (type, data) {
      if (background && recordBackgroundEvent != null) {
        recordBackgroundEvent!(ctx, type, data);
      } else {
        ctx.emit(type, data);
      }
    }, filterOutput);
    jobs[id] = job;
    try {
      await job.launch(
        launch.executable,
        launch.arguments,
        cwd,
        {
          ...environment,
          ...overrides,
          if (sandbox.verified) ...{
            'TMPDIR': workspace.root,
            'TMP': workspace.root,
            'TEMP': workspace.root,
          },
        },
        (background ? null : ctx.effectiveTimeoutMs) ??
            a['timeoutMs'] ??
            600000,
        background,
        ctx.cancellation,
      );
    } catch (_) {
      jobs.remove(id);
      rethrow;
    }
    if (background && !ctx.cancellation.cancelled) {
      return {'status': 'running', 'jobId': id};
    }
    if (ctx.cancellation.cancelled) await job.stop('cancelled');
    return job.done;
  }

  Future<void> shutdown([String reason = 'sessionClosed']) =>
      sessionJobs.shutdown(reason);
}

/// Runs an operator-configured hook with the command runner's timeout and
/// process-tree cleanup. The only input is the already redacted event.
Future<Json> runHookProcess(
  SandboxVerification sandbox,
  String executable,
  List<String> arguments,
  Map<String, String> environment,
  String input,
  int timeoutMs,
  Cancellation cancellation,
) async {
  final workspace = sandbox.policy.workspace;
  final temp = await Directory.systemTemp.resolveSymbolicLinks();
  if (p.equals(workspace, temp) || p.isWithin(workspace, temp)) {
    throw ToolFailure('hookScratchInsideWorkspace');
  }
  final dir = await Directory(temp).createTemp('harness-hook-');
  try {
    final scratch = await Directory(p.join(dir.path, 'scratch')).create();
    final runner = await Directory(p.join(dir.path, 'runner')).create();
    final launch = sandbox.backend.wrap(
      sandbox.policy.withScratch(scratch.path, runnerDirectory: runner.path),
      executable,
      arguments,
    );
    final job = _Job(newId(), runner, (_, _) {}, null);
    await job.launch(
      launch.executable,
      launch.arguments,
      workspace,
      {
        ...environment,
        for (final name in ['HOME', 'TMPDIR', 'TMP', 'TEMP'])
          name: scratch.path,
        if (Platform.isWindows) 'USERPROFILE': scratch.path,
      },
      timeoutMs,
      false,
      cancellation,
      stdinText: input,
    );
    return await job.done;
  } finally {
    await dir.delete(recursive: true);
  }
}

class _Capture {
  final File file;
  final RandomAccessFile? sink;
  int bytes = 0;
  List<int> tail = [];
  _Capture(this.file, {bool spool = true})
    : sink = spool ? file.openSync(mode: FileMode.write) : null;
  Future<void> drain(Stream<List<int>> stream) async {
    try {
      await for (final chunk in stream) {
        final keep = math.min(chunk.length, 8 * 1024 * 1024 - bytes);
        if (keep > 0) sink?.writeFromSync(chunk, 0, keep);
        bytes += chunk.length;
        tail = [...tail, ...chunk];
        if (tail.length > 16384) tail = tail.sublist(tail.length - 16384);
      }
    } finally {
      sink?.closeSync();
    }
  }
}

class _Job {
  final String id;
  final Directory dir;
  final void Function(String, Json) emit;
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
  _Job(this.id, this.dir, this.emit, this.filterOutput);
  Future<void> launch(
    String exe,
    List<String> args,
    String cwd,
    Map<String, String> env,
    int timeout,
    bool background,
    Cancellation cancellation, {
    String? stdinText,
  }) async {
    final windows = Platform.isWindows,
        marker = File(p.join(dir.absolute.path, 'status'));
    out = _Capture(File(p.join(dir.path, 'stdout')), spool: stdinText == null);
    try {
      err = _Capture(
        File(p.join(dir.path, 'stderr')),
        spool: stdinText == null,
      );
    } catch (_) {
      out.sink?.closeSync();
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
        environment: windows || stdinText != null
            ? env
            : const {'PATH': '/usr/bin:/bin'},
        includeParentEnvironment: false,
        mode: windows
            ? ProcessStartMode.normal
            : ProcessStartMode.detachedWithStdio,
      );
    } catch (_) {
      out.sink?.closeSync();
      err.sink?.closeSync();
      rethrow;
    }
    started = true;
    if (!windows) {
      final candidate = processGroup(process.pid), own = processGroup(pid);
      if (own != null && candidate != null && candidate > 1 && candidate != own)
        group = candidate;
      File('${marker.path}.ready').createSync();
    }
    emit('jobSpawned', {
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
    final inputClosed = _sendInput(windows ? const {} : env, stdinText);
    final timer = Timer(
      Duration(milliseconds: timeout),
      () => stop('timedOut'),
    );
    final progress = Timer.periodic(const Duration(seconds: 1), (_) {
      if (elapsed.elapsedMilliseconds >= 2000)
        emit('jobProgress', {
          'jobId': id,
          'elapsedMs': elapsed.elapsedMilliseconds,
          'lastLine': _lastLine(out.tail),
          'stdoutBytes': out.bytes,
          'stderrBytes': err.bytes,
        });
    });
    if (!background) cancellation.signal.then((_) => stop('cancelled'));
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
        await inputClosed;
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
        emit('jobFinished', result!);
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

  Future<void> _sendInput(Map<String, String> env, String? stdinText) async {
    final input = process.stdin;
    try {
      if (stdinText != null) input.add(utf8.encode(stdinText));
      for (final entry
          in stdinText == null
              ? env.entries
              : const <MapEntry<String, String>>[]) {
        if (!_validEnvironmentName(entry.key)) continue;
        final quoted = entry.value.replaceAll("'", "'\\''");
        input.write("export ${entry.key}='$quoted'\n");
      }
      await input.close();
    } on Exception {
      // A launcher that exits before reading the pipe reports its exit code
      // and stderr through the same path as other command failures.
    }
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
