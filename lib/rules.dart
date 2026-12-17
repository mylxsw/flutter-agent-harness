import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'runtime.dart';
import 'src/graph_files.dart' show lockGraphDirectory, closeGraphLock;
import 'storage.dart';
import 'policy.dart';
import 'src/digest.dart';
import 'workspace.dart';
import 'command.dart';

/// One append-only journal per canonical workspace.
class RuleStore {
  final File? _file;
  File get file => _file ?? (throw StateError('Hosted rules'));
  final List<Json>? _rows;
  final Workspace? _workspace;
  RuleStore._snapshot(this.root, this._rows, this._workspace) : _file = null;

  final String root;
  RuleStore(Directory home, this.root, {Workspace? workspace})
    : _rows = null,
      _workspace = workspace,
      _file = File(
        p.join(
          _policyPath(home),
          'workspaces',
          sha256.convert(utf8.encode(root)).toString(),
          'rules.jsonl',
        ),
      ) {
    if (workspace != null && p.isAbsolute(root) && workspace.root != root)
      throw ArgumentError('Workspace mismatch');
  }
  static String _policyPath(Directory home) {
    var ancestor = home.absolute;
    while (!ancestor.existsSync()) {
      if (FileSystemEntity.typeSync(ancestor.path, followLinks: false) !=
          FileSystemEntityType.notFound)
        throw FormatException('Invalid policy home');
      ancestor = ancestor.parent;
    }
    return p.normalize(
      p.join(
        ancestor.resolveSymbolicLinksSync(),
        p.relative(home.absolute.path, from: ancestor.path),
      ),
    );
  }

  String get identity => digest({'file': file.path, 'workspace': root});
  File get _receipts => File('${file.path}.receipts');

  List<Json> history({bool receipts = false}) {
    if (_rows != null) return List.unmodifiable(_rows);
    _verifyWorkspace();
    return [..._read(file), if (receipts) ..._read(_receipts)];
  }

  void _verifyWorkspace() {
    final identity = File(p.join(file.parent.path, 'workspace.json'));
    if (identity.existsSync() &&
        jsonDecode(identity.readAsStringSync())['workspace'] != root) {
      throw FormatException('Corrupt rule store workspace');
    }
  }

  String? _revisionText;
  List<Json>? _revisionRows;

  /// Reuse rule parsing only when the committed bytes are unchanged.
  List<Json> revisionSnapshot() {
    _verifyWorkspace();
    final text = _committedText(file);
    if (text != _revisionText) {
      _revisionRows = List<Json>.unmodifiable(
        _decode(text).map((row) => Map<String, dynamic>.unmodifiable(row)),
      );
      _revisionText = text;
    }
    return _revisionRows!;
  }

  String _committedText(File source) {
    if (!source.existsSync()) return '';
    final bytes = source.readAsBytesSync();
    return utf8.decode(bytes.sublist(0, bytes.lastIndexOf(10) + 1));
  }

  List<Json> _read(File source) => _decode(_committedText(source));

  List<Json> _decode(String committed) {
    final lines = committed.split('\n')..removeLast();
    return [
      for (var i = 0; i < lines.length; i++)
        _record(jsonDecode(lines[i]), i + 1),
    ];
  }

  Json _record(Object? row, int sequence) {
    Never corrupt() =>
        throw FormatException('Corrupt rule store at sequence $sequence');
    if (row is! Json ||
        row['sequence'] != sequence ||
        row['requestId'] is! String ||
        row['ruleId'] is! String)
      corrupt();
    if (row['type'] == 'ruleDuplicate') {
      if (row['fingerprint'] is! String ||
          !['ruleAdded', 'ruleRevoked'].contains(row['operation']))
        corrupt();
      return row;
    }
    if (row['type'] == 'ruleRevoked') return row;
    if (row['type'] != 'ruleAdded' ||
        row['workspace'] != root ||
        !['allow', 'deny'].contains(row['effect']))
      corrupt();
    final scope = row['scope'];
    if (scope is! Json) corrupt();
    switch (scope['kind']) {
      case 'command':
        if (scope['executable'] is! String ||
            scope['argsPrefix'] is! List ||
            (scope['argsPrefix'] as List).any((a) => a is! String) ||
            scope['cwd'] is! String)
          corrupt();
      case 'shell':
        if (scope['command'] is! String ||
            scope['cwd'] is! String ||
            scope['network'] is! bool) {
          corrupt();
        }
      case 'path':
        if (scope['path'] is! String ||
            !['exact', 'prefix'].contains(scope['match']))
          corrupt();
      case 'any':
        if (row['effect'] != 'deny') corrupt();
      default:
        corrupt();
    }
    if (row['effect'] == 'allow' &&
        (row['role'] is! String ||
            row['tool'] is! String ||
            row['toolMajor'] is! int ||
            !bounded(scope)))
      corrupt();
    return row;
  }

  List<Json> list({bool all = false}) => fold(history(), all: all);
  static List<Json> fold(List<Json> rows, {bool all = false}) {
    final revoked = rows
        .where((r) => r['type'] == 'ruleRevoked')
        .map((r) => r['ruleId'])
        .toSet();
    return [
      for (final r in rows)
        if (r['type'] == 'ruleAdded' && (all || !revoked.contains(r['ruleId'])))
          {
            ...r,
            'status': revoked.contains(r['ruleId']) ? 'revoked' : 'active',
          },
    ];
  }

  Json _update(Json Function() build) {
    if (_rows case final rows?) {
      final record = build();
      if (record['duplicate'] == true) return record;
      final row = {'sequence': rows.length + 1, ...record};
      rows.add(_record(row, rows.length + 1));
      return row;
    }
    final release = _lock(wait: true);
    try {
      final record = build();
      final identity = File(p.join(file.parent.path, 'workspace.json'));
      if (!identity.existsSync()) {
        final tmp = File('${identity.path}.${newId()}');
        tmp.writeAsStringSync(
          jsonEncode({'schemaVersion': 1, 'workspace': root}),
          flush: true,
        );
        tmp.renameSync(identity.path);
      }
      if (record['duplicate'] == true) return record;
      // Rollback readers only understand additions and revocations. Keep
      // duplicate receipts in a separate stream under the same writer lock.
      final target = record['type'] == 'ruleDuplicate' ? _receipts : file;
      final seq = _read(target).length + 1;
      final row = {'sequence': seq, ...record};
      final handle = target.openSync(mode: FileMode.append);
      try {
        final bytes = target.readAsBytesSync();
        final end = bytes.lastIndexOf(10) + 1;
        if (end != bytes.length) {
          handle.truncateSync(end);
          handle.setPositionSync(end);
        }
        handle.writeStringSync('${jsonEncode(row)}\n');
        handle.flushSync();
      } finally {
        handle.closeSync();
      }
      return row;
    } finally {
      release();
    }
  }

  // A synchronous writer in this isolate must never wait for a lock that
  // can only be released by a future on the same event loop.
  static final _held = <String>{};

  /// Hold the current file rules through an asynchronous authorization
  /// transaction. Always invoke the returned release callback in finally.
  void Function() pin() => _lock(wait: false);

  void Function() _lock({required bool wait}) {
    file.parent.createSync(recursive: true);
    final key = file.parent.resolveSymbolicLinksSync();
    if (!_held.add(key)) throw SessionBusy();
    int? fence;
    RandomAccessFile? lock;
    var released = false;
    void release() {
      if (released) return;
      released = true;
      _held.remove(key);
      try {
        lock?.closeSync();
      } finally {
        if (fence != null) closeGraphLock(fence);
      }
    }

    try {
      if (Platform.isMacOS || Platform.isLinux)
        fence = lockGraphDirectory(key, blocking: wait);
      lock = File('${file.path}.lock').openSync(mode: FileMode.append);
      lock.lockSync(wait ? FileLock.blockingExclusive : FileLock.exclusive);
      return release;
    } catch (_) {
      release();
      rethrow;
    }
  }

  Json add(Json rule, String request) {
    final effect = rule['effect'],
        scope = rule['scope'],
        workspace =
            _workspace ??
            (_rows == null && p.isAbsolute(root)
                ? Workspace(Directory(root))
                : null);
    if (!['allow', 'deny'].contains(effect) || scope is! Json)
      throw FormatException('Invalid rule');
    final name = rule['tool'];
    if (scope['kind'] == 'path') {
      try {
        if (workspace == null)
          throw FormatException('Requires a coding workspace');
        workspace.resolve(scope['path']);
      } catch (_) {
        throw FormatException('Invalid path scope');
      }
      if (!['prefix', 'exact'].contains(scope['match']) ||
          scope['match'] == 'prefix' && !scope['path'].endsWith('/'))
        throw FormatException('Invalid path scope');
    } else if (scope['kind'] == 'command') {
      if (workspace == null)
        throw FormatException('Requires a coding workspace');
      final resolved =
          CommandTools(
            workspace,
            _file?.parent ?? Directory(workspace.root),
          ).resolve({
            'executable': scope['executable'],
            'args': scope['argsPrefix'],
            'cwd': scope['cwd'],
          });
      if (scope['resolved'] != resolved['resolved'] ||
          effect == 'allow' && !bounded(resolved))
        throw FormatException('Unbounded command scope');
    } else if (scope['kind'] == 'shell') {
      if (workspace == null)
        throw FormatException('Requires a coding workspace');
      final resolved = CommandTools(
        workspace,
        _file?.parent ?? Directory(workspace.root),
      ).resolveShell(scope);
      if (resolved['cwd'] != scope['cwd'] || scope['network'] is! bool) {
        throw FormatException('Invalid shell scope');
      }
    } else if (scope['kind'] != 'any' || effect != 'deny') {
      throw FormatException('Invalid rule scope');
    }
    if (effect == 'allow' &&
        (name == null ||
            rule['role'] == null ||
            rule['toolMajor'] != 1 ||
            !bounded(scope) ||
            (name == 'run_command') != (scope['kind'] == 'command') ||
            (name == 'run_shell') != (scope['kind'] == 'shell')))
      throw FormatException('Unbounded allow rule');
    return _request('ruleAdded', rule, request, (rows) {
      for (final r in fold(rows)) {
        if (_fingerprint('ruleAdded', r) == _fingerprint('ruleAdded', rule))
          return r;
      }
      return {
        'type': 'ruleAdded',
        'workspace': root,
        'at': DateTime.now().toUtc().toIso8601String(),
        'ruleId': newId(),
        'requestId': request,
        for (final key in [
          'effect',
          'role',
          'tool',
          'toolMajor',
          'scope',
          'source',
          'toolCallId',
          'sessionId',
        ])
          if (rule.containsKey(key)) key: rule[key],
      };
    });
  }

  static String _fingerprint(String operation, Json input) => digest({
    'operation': operation,
    if (operation == 'ruleRevoked')
      'target': input['ruleId']
    else
      for (final field in ['role', 'toolMajor', 'effect', 'tool', 'scope'])
        field: input[field],
  });

  static String grantFingerprint(Json rule) => digest({
    'rule': _fingerprint('ruleAdded', rule),
    for (final field in ['source', 'sessionId', 'toolCallId'])
      field: rule[field],
  });

  static String? verifyGrant(List<Json> rows, Json intent) {
    final receipt = rows
        .where((r) => r['requestId'] == intent['operationId'])
        .singleOrNull;
    if (receipt == null) {
      if (rows.any((r) => r['requestId'] == intent['operationId']))
        throw const FormatException('Ambiguous authorization receipt');
      return null;
    }
    final original =
        receipt['type'] == 'ruleDuplicate' &&
            receipt['operation'] == 'ruleAdded'
        ? rows
              .where(
                (r) =>
                    r['ruleId'] == receipt['ruleId'] &&
                    r['type'] == 'ruleAdded',
              )
              .singleOrNull
        : receipt;
    if (original == null ||
        original['type'] != 'ruleAdded' ||
        original['effect'] != 'allow' ||
        original['tool'] != intent['name'] ||
        receipt['source'] != 'approval' ||
        receipt['sessionId'] != intent['sessionId'] ||
        receipt['toolCallId'] != intent['toolCallId'] ||
        receipt['fingerprint'] != _fingerprint('ruleAdded', original) ||
        grantFingerprint({
              ...original,
              for (final field in ['source', 'sessionId', 'toolCallId'])
                field: receipt[field],
            }) !=
            intent['grantFingerprint'])
      throw const FormatException('Authorization receipt mismatch');
    return original['ruleId'] as String;
  }

  // A duplicate has its own permanent receipt, even if the original rule
  // is revoked before the caller retries. Legacy rows double as receipts.
  Json _request(
    String operation,
    Json input,
    String request,
    Json Function(List<Json>) build,
  ) {
    final fingerprint = _fingerprint(operation, input);
    Json? duplicate;
    final row = _update(() {
      final rows = history(receipts: true);
      final prior = rows.where((r) => r['requestId'] == request).firstOrNull;
      if (prior != null) {
        final original = prior['type'] == 'ruleDuplicate'
            ? rows.firstWhere(
                (r) =>
                    r['type'] == prior['operation'] &&
                    r['ruleId'] == prior['ruleId'],
              )
            : prior;
        if (original['type'] != operation ||
            _fingerprint(operation, original) != fingerprint)
          throw FormatException('Request id reused for different input');
        return {...original, 'duplicate': true};
      }
      final record = build(rows);
      if (record['requestId'] == request)
        return {...record, 'fingerprint': fingerprint};
      duplicate = record;
      return {
        'type': 'ruleDuplicate',
        'ruleId': record['ruleId'],
        if (operation == 'ruleAdded')
          for (final field in ['sessionId', 'toolCallId', 'source'])
            if (input.containsKey(field)) field: input[field],
        'operation': operation,
        'fingerprint': fingerprint,
        'requestId': request,
      };
    });
    return duplicate == null ? row : {...duplicate!, 'duplicate': true};
  }

  Json revoke(String id, String request) =>
      _request('ruleRevoked', {'ruleId': id}, request, (rows) {
        final matches = rows.where(
          (r) => r['ruleId'] == id && r['type'] != 'ruleDuplicate',
        );
        if (matches.isEmpty) throw FormatException('Unknown rule');
        if (matches.last['type'] == 'ruleRevoked') return matches.last;
        return {'type': 'ruleRevoked', 'ruleId': id, 'requestId': request};
      });
}

/// Atomic per-workspace rule updates using the same validation, deduplication
/// and revocation semantics as the CLI journal.
class Rules {
  Rules(this.store, this.workspaceId, {this.workspace}) {
    if (workspace != null &&
        p.isAbsolute(workspaceId) &&
        workspace!.root != workspaceId)
      throw ArgumentError('Workspace mismatch');
  }
  final DocumentStore store;
  final String workspaceId;
  final Workspace? workspace;
  JournalKey get key => (collection: 'rules', id: workspaceId);

  /// A durable, random identity distinguishes two databases hosting the
  /// same workspace. Recovery never creates or mutates this identity.
  Future<String?> identity({bool create = false}) async {
    try {
      return await store.transact<String?>(
        (collection: 'ruleSources', id: workspaceId),
        (current) {
          final id = current?['id'] as String? ?? (create ? newId() : null);
          return (
            result: id,
            replacement: current == null && id != null ? {'id': id} : null,
          );
        },
      );
    } catch (e) {
      throw HostFailure('rule identity', e);
    }
  }

  RuleStore snapshot(Json? value) {
    final rows = <Json>[];
    final rules = RuleStore._snapshot(workspaceId, rows, workspace);
    if (value != null) {
      if (value['workspace'] != workspaceId)
        throw FormatException('Workspace mismatch');
      for (final item in value['rows'] as List) {
        rows.add(rules._record(item, rows.length + 1));
      }
    }
    return rules;
  }

  Future<T> _use<T>(T Function(RuleStore) action) async {
    try {
      return await store.transact<T>(key, (value) {
        final rules = snapshot(value);
        final rows = rules._rows!;
        final before = rows.length;
        final result = action(rules);
        return (
          result: result,
          replacement: rows.length == before
              ? null
              : {'workspace': workspaceId, 'rows': rows},
        );
      });
    } on FormatException {
      rethrow;
    } catch (e) {
      throw HostFailure('rules', e);
    }
  }

  Future<List<Json>> history() => _use((rules) => rules.history());
  Future<List<Json>> list({bool all = false}) =>
      _use((rules) => rules.list(all: all));
  Future<Json> add(Json rule, String request) =>
      _use((rules) => rules.add(rule, request));
  Future<Json> revoke(String id, String request) =>
      _use((rules) => rules.revoke(id, request));
}
