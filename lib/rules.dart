import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'runtime.dart';
import 'policy.dart';
import 'workspace.dart';
import 'command.dart';

/// One append-only journal per canonical workspace, outside agent-controlled files.
class RuleStore {
  final File file;
  final String root;
  RuleStore(Directory home, this.root)
    : file = File(
        p.join(
          _outside(home, root),
          'workspaces',
          sha256.convert(utf8.encode(root)).toString(),
          'rules.jsonl',
        ),
      );
  static String _outside(Directory home, String root) {
    var ancestor = home.absolute;
    while (!ancestor.existsSync()) {
      if (FileSystemEntity.typeSync(ancestor.path, followLinks: false) !=
          FileSystemEntityType.notFound)
        throw FormatException('Invalid policy home');
      ancestor = ancestor.parent;
    }
    final path = p.normalize(
      p.join(
        ancestor.resolveSymbolicLinksSync(),
        p.relative(home.absolute.path, from: ancestor.path),
      ),
    );
    if (p.equals(root, path) || p.isWithin(root, path))
      throw FormatException('Choose a policy home outside the workspace');
    return path;
  }

  List<Json> history() {
    final identity = File(p.join(file.parent.path, 'workspace.json'));
    if (identity.existsSync() &&
        jsonDecode(identity.readAsStringSync())['workspace'] != root)
      throw FormatException('Corrupt rule store workspace');
    if (!file.existsSync()) return [];
    final bytes = file.readAsBytesSync();
    final lines =
        utf8.decode(bytes.sublist(0, bytes.lastIndexOf(10) + 1)).split('\n')
          ..removeLast();
    return [for (var i = 0; i < lines.length; i++) _record(lines[i], i + 1)];
  }

  Json _record(String line, int sequence) {
    final row = jsonDecode(line);
    Never corrupt() =>
        throw FormatException('Corrupt rule store at sequence $sequence');
    if (row is! Json ||
        row['sequence'] != sequence ||
        row['requestId'] is! String ||
        row['ruleId'] is! String)
      corrupt();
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
        workspace = Workspace(Directory(root));
    if (!['allow', 'deny'].contains(effect) || scope is! Json)
      throw FormatException('Invalid rule');
    final name = rule['tool'];
    if (scope['kind'] == 'path') {
      try {
        workspace.resolve(scope['path']);
      } catch (_) {
        throw FormatException('Invalid path scope');
      }
      if (!['prefix', 'exact'].contains(scope['match']) ||
          scope['match'] == 'prefix' && !scope['path'].endsWith('/'))
        throw FormatException('Invalid path scope');
    } else if (scope['kind'] == 'command') {
      final resolved = CommandTools(workspace, file.parent).resolve({
        'executable': scope['executable'],
        'args': scope['argsPrefix'],
        'cwd': scope['cwd'],
      });
      if (scope['resolved'] != resolved['resolved'] ||
          effect == 'allow' && !bounded(resolved))
        throw FormatException('Unbounded command scope');
    } else if (scope['kind'] == 'shell') {
      final resolved = CommandTools(workspace, file.parent).resolveShell(scope);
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
    return _update(() {
      final previous = history()
          .where((r) => r['requestId'] == request)
          .firstOrNull;
      if (previous != null) {
        if (previous['type'] != 'ruleAdded' ||
            previous['effect'] != effect ||
            previous['tool'] != name ||
            jsonEncode(previous['scope']) != jsonEncode(scope))
          throw FormatException('Request id reused for different input');
        return {...previous, 'duplicate': true};
      }
      for (final r in list()) {
        if (r['requestId'] == request ||
            (r['effect'] == rule['effect'] &&
                r['role'] == rule['role'] &&
                r['tool'] == rule['tool'] &&
                jsonEncode(r['scope']) == jsonEncode(rule['scope'])))
          return {...r, 'duplicate': true};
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

  Json revoke(String id, String request) => _update(() {
    final r = history().where((r) => r['ruleId'] == id).lastOrNull;
    if (r == null) throw FormatException('Unknown rule');
    if (r['type'] == 'ruleRevoked') return {...r, 'duplicate': true};
    return {'type': 'ruleRevoked', 'ruleId': id, 'requestId': request};
  });
}
