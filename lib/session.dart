import 'agent.dart';
import 'dart:async';
import 'dart:convert';
import 'storage.dart';
import 'src/graph_files.dart' show lockGraphDirectory, closeGraphLock;
export 'storage.dart' show SessionBusy;
import 'dart:io';
import 'package:path/path.dart' as p;
import 'continuations.dart';
import 'mcp_evidence.dart';
import 'policy_host.dart' show sessionGrants;
import 'runtime.dart';
import 'transcript.dart';

class Session implements EventLog {
  final File file;
  @override
  final String sessionId = newId();
  @override
  int length = 0;
  Session.start(Directory dir) : file = File('${dir.path}/events.jsonl') {
    file.createSync(exclusive: true);
  }
  @override
  void append(Json event) {
    file.writeAsStringSync(
      '${jsonEncode(event)}\n',
      mode: FileMode.append,
      flush: true,
    );
    length++;
  }

  /// The durable conversation messages available as branch points.
  static String? messageAt(Json row) {
    final text = switch (row['type']) {
      'runStarted' => row['message'],
      'inputApplied' when row['kind'] == 'steer' => row['text'],
      'modelResponded' when row['purpose'] != 'compaction' =>
        switch (row['kind']) {
          'call' => row['content'],
          'answer' => row['text'],
          _ => null,
        },
      _ => null,
    };
    return text is String && text.trim().isNotEmpty ? text : null;
  }

  /// Reads only the first committed record without decoding the transcript.
  static Json? header(Directory directory) {
    final reader = File('${directory.path}/events.jsonl').openSync();
    try {
      final bytes = <int>[];
      while (true) {
        final chunk = reader.readSync(4096);
        final newline = chunk.indexOf(10);
        if (newline >= 0) {
          bytes.addAll(chunk.take(newline));
          return jsonDecode(utf8.decode(bytes)) as Json;
        }
        if (chunk.isEmpty) return null;
        bytes.addAll(chunk);
      }
    } finally {
      reader.closeSync();
    }
  }

  static Iterable<Json> history(
    Directory dir, {
    void Function(int)? onCommittedLength,
  }) sync* {
    final bytes = File('${dir.path}/events.jsonl').readAsBytesSync();
    // Newline commits the record. A crash can leave a partial UTF-8 tail.
    final end = bytes.lastIndexOf(10) + 1;
    yield* _rows(bytes, end);
    onCommittedLength?.call(end);
  }

  /// Read the same complete-row snapshot without blocking the event loop.
  static Future<Iterable<Json>> historyAsync(Directory dir) async {
    final bytes = await File('${dir.path}/events.jsonl').readAsBytes();
    return _rows(bytes, bytes.lastIndexOf(10) + 1);
  }

  static Iterable<Json> _rows(List<int> bytes, int end) sync* {
    for (final line in const LineSplitter().convert(
      utf8.decode(bytes.sublist(0, end)),
    )) {
      yield jsonDecode(line) as Json;
    }
  }
}

abstract class SessionJournal
    implements CheckpointAuditLog, CommitNotifications {
  @override
  void afterCommit(void Function() notify) => notify();
  List<Json> get rows;
  Continuations get continuations;
  FutureOr<void> close();
  String Function(String)? get redact;
  Json sanitize(Json event) {
    Object? sanitized(Object? value) => switch (value) {
      String text => redact!(text),
      List items => items.map(sanitized).toList(),
      Map fields => {
        for (final entry in fields.entries)
          redact!(entry.key as String): sanitized(entry.value),
      },
      _ => value,
    };
    final evidence = redactMcpEvidence(
      event,
      known: (value) => redact != null && redact!(value) != value,
    );
    final row = redact == null ? evidence : sanitized(evidence) as Json;
    // Redaction can change payloads, but never the routing, receipt or
    // ownership fields used by replay and atomic effect claims.
    if (redact != null) {
      // A terminal status is a protocol enum, including for cancellation
      // aliases. Never persist a redactor's substitute for a known state.
      if (event['type'] == 'runFinished' &&
          const {
            'completed',
            'failed',
            'incomplete',
            'denied',
            'cancelled',
            'interrupted',
            'branched',
          }.contains(event['status'])) {
        row['status'] = event['status'];
      }
      const identity = {
        'type',
        'sequence',
        'schemaVersion',
        'sessionId',
        'runId',
        'turnId',
        'requestId',
        'handoffParent',
        'expertSession',
        'cancelReceipt',
        'toolCallId',
        'parentToolCallId',
        'inputId',
        'attemptId',
        'reservationId',
        'operationId',
        'fileRoot',
        'workspace',
        'localFile',
        'name',
        'providerId',
        'kind',
        'questionId',
        'argumentsRedacted',
        'taskTree',
        'taskMetered',
        'sideEffect',
        'ruleSource',
        'grantWorkspace',
        'grantFingerprint',
      };
      Never invalid() =>
          throw const FormatException('Journal identity cannot be redacted');
      void check(Json original, Json saved) {
        for (final field in identity) {
          if (original.containsKey(field) != saved.containsKey(field) ||
              original[field] != saved[field])
            invalid();
        }
        for (final field in [
          'toolCallIds',
          'successDependencies',
          'taskWait',
          'taskReceipt',
          'taskInvocation',
          'expert',
        ]) {
          if (!identical(original[field], saved[field]) &&
              jsonEncode(original[field]) != jsonEncode(saved[field]))
            invalid();
        }
        // A malformed provider call is never equivalent to empty arguments.
        // Preserve the protocol error even if its diagnostic is redacted.
        if (original['argumentsError'] case final Json error) {
          if (saved['argumentsError']?['code'] != error['code']) {
            saved['argumentsError'] = {
              'code': error['code'] == 'invalidJson'
                  ? 'invalidJson'
                  : 'notAnObject',
            };
          }
        }
        // History may display protected evidence. It can never be used as
        // the arguments of an executable checkpoint after the substitution.
        if (original.containsKey('arguments') != saved.containsKey('arguments'))
          invalid();
        if (original.containsKey('arguments') &&
            jsonEncode(original['arguments']) !=
                jsonEncode(saved['arguments'])) {
          saved['argumentsRedacted'] = true;
        }
        for (final field in ['checkpoint', 'next', 'calls', 'remainingCalls']) {
          final from = original[field], to = saved[field];
          if (from is Json && to is Json) {
            check(from, to);
          } else if (from is List && to is List && from.length == to.length) {
            for (var i = 0; i < from.length; i++) {
              if (from[i] is! Json || to[i] is! Json) invalid();
              check(from[i], to[i]);
            }
          } else if (from != to) {
            invalid();
          }
        }
      }

      check(evidence, row);
      if (const {'expertHandoff', 'expertRequest'}.contains(event['type']) &&
          event['input'] != row['input']) {
        invalid();
      }
    }
    if (event['requestInputSha256'] case final String identity
        when event['type'] == 'runStarted' &&
            RegExp(r'^[0-9a-f]{64}$').hasMatch(identity)) {
      row['requestInputSha256'] = identity;
    }
    if (event['inputTextSha256'] case final String identity
        when (event['type'] == 'inputReceived' ||
                event['type'] == 'inputApplied') &&
            RegExp(r'^[0-9a-f]{64}$').hasMatch(identity)) {
      row['inputTextSha256'] = identity;
    }
    return row;
  }

  Json record(Json data) {
    final event = {
      ...data,
      'schemaVersion': 1,
      'sessionId': sessionId,
      'sequence': length + 1,
    };
    append(event);
    return event;
  }
}

class SessionWriter extends SessionJournal {
  static final _claimed = <String>{};
  @override
  final List<Json> rows;
  @override
  late final continuations = FileContinuations(Directory(key), redact: redact);
  final String key;
  final String Function(String)? redact;
  final RandomAccessFile lock, journal;
  final int? _directoryLock;
  @override
  final String sessionId;
  @override
  int length;
  SessionWriter._(
    this.key,
    this.rows,
    this.redact,
    this.lock,
    this._directoryLock,
    this.journal,
    this.sessionId,
    this.length,
  );
  // Keep the original Dart file lock on other IO platforms. macOS and
  // Linux also need an isolate-independent descriptor lock.
  static int? _directoryFence(String path) =>
      Platform.isMacOS || Platform.isLinux ? lockGraphDirectory(path) : null;

  static bool active(Directory dir) {
    if (_claimed.contains(dir.resolveSymbolicLinksSync())) return true;
    final file = File('${dir.path}/writer.lock');
    if (!file.existsSync()) return false;
    // A process-wide POSIX record lock alone cannot distinguish isolates.
    try {
      final fd = _directoryFence(dir.path);
      if (fd != null) closeGraphLock(fd);
    } on SessionBusy {
      return true;
    }
    final lock = file.openSync();
    try {
      lock.lockSync(FileLock.shared);
      return false;
    } on FileSystemException {
      return true;
    } finally {
      lock.closeSync();
    }
  }

  static Future<SessionWriter> open(
    Directory dir, {
    String Function(String)? redact,
    void Function(List<Json>)? onVerifiedHistory,
  }) async {
    final key = dir.resolveSymbolicLinksSync();
    if (!_claimed.add(key)) throw SessionBusy();
    RandomAccessFile? lock, journal;
    int? directoryLock;
    try {
      for (var retry = 0; ; retry++) {
        try {
          directoryLock = _directoryFence(key);
          break;
        } on SessionBusy {
          if (retry == 5) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }
      lock = File('$key/writer.lock').openSync(mode: FileMode.append);
      for (var retry = 0; ; retry++) {
        try {
          lock.lockSync(FileLock.exclusive);
          break;
        } on FileSystemException {
          if (retry == 5) throw SessionBusy();
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }
      final file = File('$key/events.jsonl');
      final bytes = file.readAsBytesSync();
      final end = bytes.lastIndexOf(10) + 1;
      final rows = Session._rows(bytes, end).toList();
      for (var i = 0; i < rows.length; i++) {
        if (rows[i]['sequence'] != i + 1 ||
            rows[i]['sessionId'] != rows.first['sessionId'])
          throw FormatException('Corrupt journal at sequence ${i + 1}');
      }
      onVerifiedHistory?.call(rows);
      journal = file.openSync(mode: FileMode.append);
      if (end < bytes.length) {
        journal.truncateSync(end);
        journal.setPositionSync(end);
        journal.flushSync();
      }
      return SessionWriter._(
        key,
        rows,
        redact,
        lock,
        directoryLock,
        journal,
        rows.first['sessionId'] as String,
        rows.length,
      );
    } catch (_) {
      try {
        journal?.closeSync();
      } finally {
        _release(key, lock, directoryLock);
      }
      rethrow;
    }
  }

  static void _release(String key, RandomAccessFile? lock, int? fd) {
    try {
      lock?.closeSync();
    } finally {
      if (fd != null) closeGraphLock(fd);
      _claimed.remove(key);
    }
  }

  bool _auditPending = false;
  void Function(void Function() append)? claimEffect;

  @override
  void append(Json event) {
    final claim = claimEffect;
    if (claim != null && event['type'] == 'toolStarted' && isEffect(event)) {
      claim(() => _append(event, sync: true));
    } else {
      _append(event, sync: true);
    }
  }

  @override
  void appendCheckpointAudit(Json event) => _append(event, sync: false);

  @override
  void syncCheckpointAudit() {
    if (!_auditPending) return;
    journal.flushSync();
    _auditPending = false;
  }

  void _append(Json event, {required bool sync}) {
    final row = sanitize(event);
    journal.writeStringSync('${jsonEncode(row)}\n');
    _auditPending = true;
    if (sync) syncCheckpointAudit();
    length++;
    rows.add(row);
  }

  void close() {
    try {
      try {
        syncCheckpointAudit();
      } finally {
        journal.closeSync();
      }
    } finally {
      _release(key, lock, _directoryLock);
    }
  }
}

class SessionFeed {
  final Directory directory;
  SessionFeed(this.directory);
  Stream<String> lines({
    int after = 0,
    bool follow = false,
    bool Function()? keepFollowing,
  }) async* {
    final file = File('${directory.path}/events.jsonl');
    var offset = 0, sequence = 0;
    if (after < 0) throw FormatException('Cursor beyond history');
    do {
      // Check ownership before the final read to include the last receipt.
      final more = follow && (keepFollowing?.call() ?? true);
      final reader = file.openSync();
      try {
        reader.setPositionSync(offset);
        final bytes = reader.readSync(reader.lengthSync() - offset);
        var start = 0;
        for (var i = 0; i < bytes.length; i++) {
          if (bytes[i] != 10) continue;
          final line = utf8.decode(bytes.sublist(start, i + 1));
          if (jsonDecode(line)['sequence'] != ++sequence)
            throw FormatException('Corrupt sequence');
          offset += i + 1 - start;
          start = i + 1;
          if (sequence > after) yield line;
        }
      } finally {
        reader.closeSync();
      }
      if (after > sequence) throw FormatException('Cursor beyond history');
      if (!more) return;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    } while (true);
  }

  Stream<Json> events({int after = 0, bool follow = false}) =>
      lines(after: after, follow: follow).map((s) => jsonDecode(s) as Json);
}

class SessionStore {
  final Directory directory;
  SessionStore(this.directory);
  Directory create(
    Directory workspace, {
    ({String id, int occurrence})? schedule,
    AgentBinding? agent,
    String? handoffParent,
  }) {
    final path = workspace.resolveSymbolicLinksSync();
    if (!Directory(path).existsSync())
      throw FormatException('Workspace must be a directory');
    if (agent != null && agent.identity['workspace'] != path) {
      throw ArgumentError('Agent workspace differs from session.');
    }
    agent?.checkAuthority();
    final root = _root();
    final id = newId();
    final dir = Directory(p.join(root, id))..createSync();
    _writeHistory(dir, id, [
      {
        'schemaVersion': 1,
        'type': 'sessionCreated',
        'workspace': path,
        if (agent != null) 'agent': agent.identity,
        if (handoffParent != null) 'handoffParent': handoffParent,
        if (schedule != null)
          'schedule': {'id': schedule.id, 'occurrence': schedule.occurrence},
      },
    ]);
    return dir;
  }

  String _root() {
    var ancestor = directory.absolute;
    while (!ancestor.existsSync()) {
      if (ancestor.parent.path == ancestor.path)
        throw FormatException('Invalid store');
      ancestor = ancestor.parent;
    }
    final root = p.normalize(
      p.join(
        ancestor.resolveSymbolicLinksSync(),
        p.relative(directory.absolute.path, from: ancestor.path),
      ),
    );
    directory.createSync(recursive: true);
    return root;
  }

  /// Creates a separate session up to and including the selected message.
  /// The workspace itself remains shared. No source journal or files are edited.
  Directory branch(Directory workspace, String sourceId, int sequence) {
    final path = workspace.resolveSymbolicLinksSync();
    final source = resolveId(sourceId);
    if (Session.history(source).any(
      (row) =>
          row['agent'] != null && row['type'] == 'sessionCreated' ||
          row['type'] == 'expertHandoff',
    )) {
      throw const FormatException('Named agent sessions cannot be branched.');
    }
    final prefix = branchPrefix(
      Session.history(source),
      sourceId,
      sequence,
      path,
    );
    final root = _root();
    final id = newId();
    final staging = Directory(root).createTempSync('.branch-');
    try {
      final dir = Directory(p.join(staging.path, id))..createSync();
      final oldContinuations = FileContinuations(source);
      final continuations = FileContinuations(dir);
      for (final row in prefix) {
        final adapter = row['continuation']?['adapter'];
        if (adapter is! String) continue;
        final data = oldContinuations.read(row, adapter);
        if (data != null) {
          continuations.save(row['attemptId'], adapter, data['data']);
        }
      }
      _writeHistory(dir, id, prefix);
      return dir.renameSync(p.join(root, id));
    } finally {
      staging.deleteSync(recursive: true);
    }
  }

  void _writeHistory(Directory dir, String id, List<Json> rows) {
    final journal = File(
      p.join(dir.path, 'events.jsonl'),
    ).openSync(mode: FileMode.write);
    try {
      for (final (index, row) in rows.indexed) {
        journal.writeStringSync(
          '${jsonEncode({'schemaVersion': 1, ...row, 'sessionId': id, 'sequence': index + 1})}\n',
        );
      }
      journal.flushSync();
    } finally {
      journal.closeSync();
    }
  }

  List<Directory> list() {
    if (!directory.existsSync()) return [];
    File journal(Directory d) => File('${d.path}/events.jsonl');
    return directory
        .listSync(followLinks: false)
        .whereType<Directory>()
        .where((d) => journal(d).existsSync())
        .toList()
      ..sort(
        (a, b) => journal(
          b,
        ).lastModifiedSync().compareTo(journal(a).lastModifiedSync()),
      );
  }

  Directory resolveId(String id) {
    if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(id))
      throw FormatException('Invalid session ID');
    final direct = Directory(p.join(directory.path, id));
    final journal = p.join(direct.path, 'events.jsonl');
    if (FileSystemEntity.typeSync(direct.path, followLinks: false) ==
            FileSystemEntityType.directory &&
        FileSystemEntity.typeSync(journal, followLinks: false) ==
            FileSystemEntityType.file) {
      final first = Session.header(direct);
      if (first?['type'] == 'sessionCreated' && first?['sessionId'] == id) {
        return direct;
      }
    }
    throw StateError('Unknown session');
  }
}

// Use the same boundary rule when making a cut and when reading its lineage.
bool _isBranchPoint(Json row) =>
    Session.messageAt(row) != null ||
    row['runId'] is String &&
        switch (row['type']) {
          'runFinished' =>
            row['status'] != 'branched' && row['answer'] is String,
          'replyRegenerated' => row['answer'] is String,
          'replyDeleted' || 'replyRestored' => row['operationId'] is String,
          _ => false,
        };

// A copied row belongs to the earliest branch cut that includes it.
// Journal envelopes are local to the new session, task receipts are not.
class BranchSources {
  final _cuts = <({int through, String owner})>[];

  BranchSources(List<Json> rows) {
    var lastMarker = 0;
    for (final (index, row) in rows.indexed) {
      if (row['type'] != 'sessionBranched') continue;
      final cut = row['sourceSequence'];
      final source = row['sourceSessionId'];
      final owner = row['inheritedSessionId'] ?? source;
      if (cut is! int ||
          cut <= lastMarker ||
          cut > index ||
          row['sequence'] != index + 1 ||
          source is! String ||
          owner is! String ||
          source == row['sessionId'] ||
          owner == row['sessionId'] ||
          !_isBranchPoint(rows[cut - 1])) {
        throw const FormatException('Invalid session branch boundary');
      }
      for (var n = cut; n < index; n++) {
        final event = rows[n];
        if (event['type'] != 'grantRevoked' &&
            !(event['type'] == 'runFinished' &&
                event['status'] == 'branched')) {
          throw const FormatException('Invalid branch suffix');
        }
      }
      _cuts.add((through: cut, owner: owner));
      lastMarker = index + 1;
    }
  }

  String ownerAt(int sequence, String local) {
    var low = 0, high = _cuts.length;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      if (_cuts[mid].through < sequence) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    return low < _cuts.length ? _cuts[low].owner : local;
  }
}

List<Json> branchPrefix(
  Iterable<Json> history,
  String sourceId,
  int sequence,
  String? path,
) {
  final rows = history is List<Json> ? history : history.toList();
  final owner = BranchSources(rows).ownerAt(sequence, sourceId);
  final prefix = [
    for (final row in rows.take(sequence > 0 ? sequence : 0)) {...row},
  ];
  prepareBranch(prefix, sourceId, sequence, path);
  // A second branch may cut before the first marker. Carry the original
  // owner of that segment without changing the direct source or receipts.
  if (owner != sourceId) prefix.last['inheritedSessionId'] = owner;
  return prefix;
}

void prepareBranch(
  List<Json> prefix,
  String sourceId,
  int sequence,
  String? path,
) {
  final boundary = prefix.lastOrNull;
  if (boundary == null ||
      prefix.length != sequence ||
      !_isBranchPoint(boundary)) {
    throw const FormatException('Select a message in this session.');
  }
  for (final (index, row) in prefix.indexed) {
    if (row['sequence'] != index + 1 || row['sessionId'] != sourceId) {
      throw FormatException('Corrupt journal at sequence ${index + 1}');
    }
  }
  final transcript = Transcript.fold(prefix);
  if (transcript.workspace != path) {
    throw const FormatException('Session belongs to another workspace.');
  }
  if (transcript.unresolved.isNotEmpty ||
      transcript.jobs.values.any((row) => row['type'] == 'jobSpawned')) {
    throw const FormatException('Select a message without an open effect.');
  }

  final run = transcript.unfinished.singleOrNull;
  if (transcript.unfinished.isNotEmpty &&
      (run == null || run['runId'] != boundary['runId'])) {
    throw const FormatException('Select a message outside an unfinished turn.');
  }
  if (run != null) {
    // Finish the copied turn without a checkpoint. A visible assistant
    // preamble is a message here, but its proposed tools are past the cut.
    prefix.add({
      'type': 'runFinished',
      'runId': run['runId'],
      'status': 'branched',
      if (boundary['type'] == 'modelResponded')
        'answer': Session.messageAt(boundary),
    });
  }
  // Only the original session is a result of the scheduled occurrence.
  prefix.first.remove('schedule');
  final consumed = {
    for (final row in prefix)
      if (const {
        'runStarted',
        'inputApplied',
        'inputDiscarded',
      }.contains(row['type']))
        row['inputId'],
  };
  // A receipt can precede the cutoff even when its delivery comes after it.
  // Keep the sequence slot for journal references without copying that input.
  for (final (index, row) in prefix.indexed) {
    if (row['type'] == 'inputReceived' && !consumed.contains(row['inputId'])) {
      prefix[index] = {'type': 'branchInputOmitted'};
    }
  }
  prefix.addAll([
    for (final grant in sessionGrants(prefix))
      {'type': 'grantRevoked', 'grantId': grant['grantId']},
    {
      'type': 'sessionBranched',
      'sourceSessionId': sourceId,
      'sourceSequence': sequence,
    },
  ]);
}
