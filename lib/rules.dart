import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'runtime.dart';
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
  RuleStore(Directory home, this.root)
    : _rows = null,
      _workspace = null,
      _file = File(
        p.join(
          _policyPath(home),
          'workspaces',
          sha256.convert(utf8.encode(root)).toString(),
          'rules.jsonl',
        ),
      );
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

  List<Json> history() {
    if (_rows != null) return List.unmodifiable(_rows);
    final identity = File(p.join(file.parent.path, 'workspace.json'));
    if (identity.existsSync() &&
        jsonDecode(identity.readAsStringSync())['workspace'] != root)
      throw FormatException('Corrupt rule store workspace');
    if (!file.existsSync()) return [];
    final bytes = file.readAsBytesSync();
    final lines =
        utf8.decode(bytes.sublist(0, bytes.lastIndexOf(10) + 1)).split('\n')
          ..removeLast();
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
    file.parent.createSync(recursive: true);
    final lock = File('${file.path}.lock').openSync(mode: FileMode.append);
    try {
      lock.lockSync(FileLock.blockingExclusive);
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
      final seq = history().length + 1;
      final row = {'sequence': seq, ...record};
      final handle = file.openSync(mode: FileMode.append);
      try {
        final bytes = file.readAsBytesSync();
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
      lock.closeSync();
    }
  }

  Json add(Json rule, String request) {
    final effect = rule['effect'],
        scope = rule['scope'],
        workspace = _rows == null ? Workspace(Directory(root)) : _workspace;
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
      final rows = history();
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
    if (workspace != null && workspace!.root != workspaceId)
      throw ArgumentError('Workspace mismatch');
  }
  final DocumentStore store;
  final String workspaceId;
  final Workspace? workspace;
  JournalKey get key => (collection: 'rules', id: workspaceId);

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
