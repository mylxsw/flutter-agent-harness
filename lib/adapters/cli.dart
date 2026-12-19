import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../external_agent.dart';
import '../policy_host.dart' show digest;
import '../runtime.dart' show Json;
import '../session.dart' show SessionBusy;
import '../src/graph_files.dart';
import 'storage.dart';

enum ExternalCliProtocol { harness, codex }

/// A one-turn NDJSON process. The POSIX supervisor owns the process group and
/// status files independently of the watcher process, including across SIGKILL.
final class CliAgentAdapter extends ExternalAgentAdapter {
  CliAgentAdapter({
    required Directory directory,
    required this.executable,
    required this.protocol,
    List<String> arguments = const [],
    Map<String, String>? environment,
    this.python = 'python3',
  }) : _directory = privateDirectory(directory),
       arguments = List.unmodifiable(arguments),
       _environment = environment == null
           ? null
           : Map.unmodifiable(environment);

  final Directory _directory;
  final String executable, python;
  final ExternalCliProtocol protocol;
  final List<String> arguments;
  final Map<String, String>? _environment;

  @override
  ExternalAgentCapabilities get capabilities => const ExternalAgentCapabilities(
    ExternalAgentMode.hybrid,
    reconnect: true,
  );

  @override
  Future<ExternalReceipt> dispatch(ExternalDispatch request) async {
    final receipt = _receipt(request.key);
    final directory = privateDirectory(_job(receipt));
    final spec = _file(directory, 'dispatch.json');
    final fingerprint = digest({
      'argv': _argv,
      'protocol': protocol.name,
      'prompt': request.prompt,
      'workspace': request.workspace,
    });
    final int lock;
    try {
      lock = lockGraphDirectory(_directory.path)!;
    } on SessionBusy {
      throw const ExternalDispatchContended();
    }
    try {
      final previous = readExternalJson(spec);
      if (previous != null && previous['digest'] != fingerprint) {
        throw StateError('CLI dispatch key conflicts with existing input');
      }
      if (_file(directory, 'status.json').existsSync() ||
          _file(directory, 'cancel.json').existsSync()) {
        return receipt;
      }
      if (previous == null) {
        // The prompt is removed by the supervisor before it spawns the agent.
        writeExternalJson(_file(directory, 'input.json'), {
          'prompt': request.prompt,
        });
        writeExternalJson(spec, {
          'digest': fingerprint,
          'workspace': request.workspace,
          'argv': _argv,
          'createdAt': DateTime.now().toUtc().toIso8601String(),
        });
      }
    } finally {
      closeGraphLock(lock);
    }
    await Process.start(
      python,
      ['-c', _supervisor, directory.path],
      environment: _environment,
      includeParentEnvironment: _environment == null,
      mode: ProcessStartMode.detached,
    );
    return receipt;
  }

  List<String> get _argv => [
    executable,
    'exec',
    '--json',
    if (protocol == ExternalCliProtocol.codex) ...[
      '--sandbox',
      'read-only',
      '--skip-git-repo-check',
    ],
    ...arguments,
    if (protocol == ExternalCliProtocol.codex) '-',
  ];

  @override
  Future<ExternalReceipt?> recover(String key) async {
    final receipt = _receipt(key);
    return _file(_job(receipt), 'dispatch.json').existsSync() ? receipt : null;
  }

  @override
  Future<void> cancel(String key, ExternalReceipt? receipt) async {
    final directory = privateDirectory(_job(_receipt(key)));
    writeExternalJson(_file(directory, 'cancel.json'), {});
  }

  @override
  Stream<void> changes(ExternalReceipt receipt) => _job(receipt)
      .watch(events: FileSystemEvent.all)
      .where(
        (event) => const {
          'stdout.jsonl',
          'status.json',
          'cancel.json',
        }.contains(p.basename(event.path)),
      )
      .map<void>((_) {});

  @override
  Future<ExternalObservation> poll(ExternalReceipt receipt) async {
    final directory = _job(receipt);
    final running = _ownsGroup(directory);
    // Read after checking ownership so an already-exited supervisor's final
    // status is visible before we classify an interrupted launch.
    final status = readExternalJson(_file(directory, 'status.json'));
    final output = _file(directory, 'stdout.jsonl');
    final size = output.existsSync() ? output.lengthSync() : 0;
    final data = <String, dynamic>{
      if (status?['pid'] case final int pid) 'pid': pid,
      if (status?['exitCode'] case final int code) 'exitCode': code,
    };
    final deltas = StringBuffer();
    var completed = false, failed = false;
    for (final event in _output(output, size)) {
      switch (event['type']) {
        case 'session_started':
          data['sessionId'] = event['sessionId'];
        case 'thread.started':
          data['sessionId'] = event['thread_id'];
        case 'assistant_delta':
          if (event['text'] case final String text) deltas.write(text);
        case 'turn_finished':
          completed = event['status'] == 'completed';
          if (event['answer'] case final answer?) data['answer'] = answer;
        case 'item.completed':
          if (event['item'] case {
            'type': 'agent_message',
            'text': final String text,
          }) {
            data['answer'] = text;
          }
        case 'turn.completed':
          completed = true;
        case 'turn.failed':
          failed = true;
      }
    }
    if (!data.containsKey('answer') && deltas.isNotEmpty) {
      data['answer'] = deltas.toString();
    }
    final created = readExternalJson(
      _file(directory, 'dispatch.json'),
    )?['createdAt'];
    final starting =
        status == null &&
        created is String &&
        DateTime.now().difference(DateTime.parse(created)) <
            const Duration(seconds: 3);
    final state = switch (status?['state']) {
      'cancelled' => TaskState.cancelled,
      null when !running && _file(directory, 'cancel.json').existsSync() =>
        TaskState.cancelled,
      'finished' when status?['exitCode'] == 0 && completed && !failed =>
        TaskState.succeeded,
      'finished' || 'failed' => TaskState.failed,
      _ when running || starting => TaskState.running,
      _ => TaskState.waitingInput,
    };
    if (state == TaskState.waitingInput)
      data['reason'] = 'supervisorInterrupted';
    return ExternalObservation(state, progress: '$size', data: data);
  }

  bool _ownsGroup(Directory directory) {
    if (!directory.existsSync()) return false;
    try {
      closeGraphLock(lockGraphDirectory(directory.path)!);
      return false;
    } on SessionBusy {
      return true;
    }
  }

  /// Read only complete NDJSON frames and bound work for each status check.
  Iterable<Json> _output(File file, int size) sync* {
    if (size == 0) return;
    const limit = 256 * 1024;
    final handle = file.openSync();
    try {
      if (size > limit) {
        // Preserve the initial session ID while reading a bounded output tail.
        yield* _frames(handle.readSync(16 * 1024)).where(
          (event) => const {
            'session_started',
            'thread.started',
          }.contains(event['type']),
        );
        handle.setPositionSync(size - limit);
      }
      yield* _frames(
        handle.readSync(size > limit ? limit : size),
        skipFirst: size > limit,
      );
    } finally {
      handle.closeSync();
    }
  }

  Iterable<Json> _frames(List<int> bytes, {bool skipFirst = false}) sync* {
    final lines = utf8.decode(bytes, allowMalformed: true).split('\n');
    for (var i = skipFirst ? 1 : 0; i < lines.length - 1; i++) {
      try {
        if (jsonDecode(lines[i]) case final Json event) yield event;
      } on FormatException {
        // Some CLI versions also print diagnostic lines to stdout.
      }
    }
  }

  ExternalReceipt _receipt(String key) =>
      ExternalReceipt(externalKey('cli', key));

  Directory _job(ExternalReceipt receipt) {
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(receipt.id)) {
      throw ArgumentError('Invalid CLI receipt');
    }
    return Directory(p.join(_directory.path, receipt.id));
  }

  static File _file(Directory parent, String name) =>
      File(p.join(parent.path, name));
}

/// The group leader is retained until after group cleanup, so signals cannot
/// hit a PID recycled after wait. Recovered Dart processes never signal a PID.
const _supervisor = r'''
import fcntl
import json
import os
import select
import signal
import subprocess
import sys
import time

os.umask(0o077)
job = sys.argv[1]
lock = os.open(job, os.O_RDONLY)
fcntl.flock(lock, fcntl.LOCK_EX)

def path(name):
    return os.path.join(job, name)

def store(state, **fields):
    with open(path('status.tmp'), 'w') as f:
        json.dump(dict(state=state, **fields), f)
        f.flush()
        os.fsync(f.fileno())
    os.replace(path('status.tmp'), path('status.json'))
    os.fsync(lock)

def cancelled():
    return os.path.exists(path('cancel.json'))

def watch_exit(child):
    # Report the exit without reaping: the zombie keeps its process group id
    # reserved until the group has been killed.
    if hasattr(os, 'waitid'):
        return lambda: os.waitid(os.P_PID, child.pid,
                                 os.WEXITED | os.WNOHANG | os.WNOWAIT) is not None
    # macOS has os.waitid only since Python 3.13; kqueue covers older versions.
    queue = select.kqueue()
    try:
        queue.control([select.kevent(child.pid, select.KQ_FILTER_PROC,
                                     select.KQ_EV_ADD, select.KQ_NOTE_EXIT)], 0)
    except ProcessLookupError:
        return lambda: True
    # The exit event is delivered once, so remember it.
    events = []

    def exited():
        if not events:
            events.extend(queue.control(None, 1, 0))
        return bool(events)

    return exited

def send(child, sig, exited):
    try:
        os.killpg(child.pid, sig)
    except ProcessLookupError:
        pass
    except PermissionError:
        # Darwin returns EPERM for a group containing only zombies.
        if not exited():
            raise

if os.path.exists(path('status.json')):
    sys.exit(0)

child = None
exited = lambda: False
try:
    store('starting', supervisor=os.getpid())
    with open(path('dispatch.json')) as f:
        spec = json.load(f)
    with open(path('input.json')) as f:
        prompt = json.load(f)['prompt'].encode()
    os.unlink(path('input.json'))
    if cancelled():
        store('cancelled')
        sys.exit(0)
    # An anonymous file supplies stdin without putting the prompt in argv or
    # blocking the supervisor if the executable stops reading its input.
    import tempfile
    with tempfile.TemporaryFile(dir=job) as stdin, open(path('stdout.jsonl'), 'wb') as stdout:
        stdin.write(prompt)
        stdin.seek(0)
        child = subprocess.Popen(spec['argv'], cwd=spec['workspace'],
                                 stdin=stdin, stdout=stdout, stderr=subprocess.DEVNULL,
                                 start_new_session=True)
    exited = watch_exit(child)
    store('running', pid=child.pid, supervisor=os.getpid())
    while not cancelled():
        if exited():
            break
        time.sleep(0.05)
    stopped = cancelled()
    if stopped:
        send(child, signal.SIGTERM, exited)
        time.sleep(0.2)
    send(child, signal.SIGKILL, exited)
    code = child.wait()
    store('cancelled' if stopped else 'finished', exitCode=code)
except Exception:
    try:
        if child is not None and child.returncode is None:
            try:
                send(child, signal.SIGKILL, exited)
            except OSError:
                child.kill()
            child.wait()
    finally:
        store('failed')
''';
