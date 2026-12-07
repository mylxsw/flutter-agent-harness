import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'private_file.dart';
import 'runtime.dart' show Json, newId;
import 'session.dart';

const _unavailable = FormatException(
  'Offline input credential policy is unavailable. Resume the session in its receiving CLI and retry.',
);

/// An immutable read of the trusted settings file. Its contents and resolved
/// location travel with the credential declarations derived from this revision.
final class InputSettingsSnapshot {
  final String path;
  final String? _resolved;
  final String? _contents;

  InputSettingsSnapshot._(this.path, this._resolved, this._contents);

  factory InputSettingsSnapshot.read(File file, String workspace) {
    final path = p.normalize(p.absolute(file.path));
    _outsideWorkspace(path, workspace);
    if (FileSystemEntity.typeSync(path, followLinks: false) ==
        FileSystemEntityType.notFound) {
      return InputSettingsSnapshot._(path, null, null);
    }
    final resolved = File(path).resolveSymbolicLinksSync();
    _outsideWorkspace(resolved, workspace);
    return InputSettingsSnapshot._(
      path,
      resolved,
      File(resolved).readAsStringSync(),
    );
  }

  Json get document {
    if (_contents == null) return const {};
    final decoded = jsonDecode(_contents);
    if (decoded is! Json) throw _unavailable;
    return decoded;
  }

  void requireCurrent(String workspace) {
    final current = InputSettingsSnapshot.read(File(path), workspace);
    if (current._resolved != _resolved || current._contents != _contents) {
      throw _unavailable;
    }
  }
}

void _outsideWorkspace(String path, String workspace) {
  if (!p.isAbsolute(path) ||
      p.equals(path, workspace) ||
      p.isWithin(workspace, path)) {
    throw _unavailable;
  }
}

/// Share the lock used by the settings writer. Rechecking file identity also
/// detects edits made without taking that lock.
T _withSettingsLock<T>(String path, String workspace, T Function() action) {
  _outsideWorkspace(path, workspace);
  RandomAccessFile? lock;
  try {
    final parent = File(path).parent;
    if (parent.existsSync()) {
      _outsideWorkspace(parent.resolveSymbolicLinksSync(), workspace);
      final lockPath = '$path.lock';
      final kind = FileSystemEntity.typeSync(lockPath, followLinks: false);
      if (kind != FileSystemEntityType.notFound &&
          kind != FileSystemEntityType.file)
        throw _unavailable;
      lock = File(lockPath).openSync(mode: FileMode.append);
      lock.lockSync(FileLock.blockingShared);
    }
  } on FileSystemException {
    lock?.closeSync();
    throw _unavailable;
  }
  try {
    return action();
  } finally {
    lock?.closeSync();
  }
}

/// Non-secret references supplied by the receiving CLI. The policy seal also
/// checks the effective values so a missing or different sender environment
/// cannot silently weaken the policy.
typedef InputPolicySource = ({
  InputSettingsSnapshot settings,
  Iterable<String> environmentNames,
  Map<String, String> environment,
  Iterable<String> credentials,
});

class InputPolicy {
  static const event = 'inputPolicyBound';
  static const _filename = 'input-policy.json';
  static const _version = 2;

  static void bind(
    Directory session,
    String workspace,
    SessionWriter writer,
    InputPolicySource Function()? source, {
    bool hasCredentials = false,
  }) {
    final prior = Session.history(
      session,
    ).where((row) => row['type'] == event).lastOrNull;
    if (source == null) {
      // A generic host without a configured policy must preserve an existing
      // terminal binding, but cannot reuse it for new unmanaged credentials.
      if (!hasCredentials && prior != null) return;
      final mode = hasCredentials ? 'unavailable' : 'unconfigured';
      if (prior?['mode'] != mode) writer.record({'type': event, 'mode': mode});
      return;
    }

    try {
      final policy = source();
      final settings = policy.settings;
      final target = _file(session, workspace);
      final names = policy.environmentNames.toSet().toList()..sort();
      final snapshot = _snapshot(settings, names, policy.environment);
      final expected = policy.credentials
          .where((value) => value.isNotEmpty)
          .toSet();
      if (!snapshot.values.containsAll(expected)) throw _unavailable;
      _withSettingsLock(settings.path, workspace, () {
        settings.requireCurrent(workspace);
        if (prior?['mode'] == 'bound') {
          try {
            final data = _readMetadata(target, prior!['sequence'] as int);
            if (data['config'] == settings.path &&
                jsonEncode(data['environment']) == jsonEncode(names) &&
                data['seal'] ==
                    _seal(
                      data['key'],
                      data['revision'],
                      settings,
                      snapshot.env,
                    )) {
              return;
            }
          } on Exception {
            // A live receiver can replace expired or missing metadata.
          }
        }
        final revision = writer.length + 1;
        final key = newId() + newId();
        final metadata = {
          'version': _version,
          'revision': revision,
          'config': settings.path,
          'environment': names,
          'key': key,
          'seal': _seal(key, revision, settings, snapshot.env),
        };
        final temp = File('${target.path}.${newId()}');
        try {
          temp.createSync(exclusive: true);
          restrictPrivateFile(temp);
          temp.writeAsStringSync(jsonEncode(metadata), flush: true);
          settings.requireCurrent(workspace);
          temp.renameSync(target.path);
          writer.record({'type': event, 'mode': 'bound'});
        } finally {
          if (temp.existsSync()) temp.deleteSync();
        }
      });
    } on Exception {
      // Preserve live input and prevent use of a stale offline policy.
      if (prior?['mode'] != 'unavailable') {
        writer.record({'type': event, 'mode': 'unavailable'});
      }
    }
  }

  static T admitOffline<T>(
    Directory session,
    List<Json> rows,
    Map<String, String> environment,
    T Function(Set<String>) accept,
  ) {
    final binding = rows.where((row) => row['type'] == event).lastOrNull;
    if (binding?['mode'] == 'unconfigured' ||
        binding == null && !rows.any((row) => row['type'] == 'runStarted')) {
      return accept({});
    }
    if (binding?['mode'] != 'bound') throw _unavailable;
    final (workspace, data) = _requirePolicy(() {
      final workspace =
          rows
                  .where(
                    (row) => [
                      'sessionCreated',
                      'sessionAttached',
                    ].contains(row['type']),
                  )
                  .last['workspace']
              as String;
      return (
        workspace,
        _readMetadata(_file(session, workspace), binding!['sequence'] as int),
      );
    });
    final String config = data['config'];
    return _withSettingsLock(config, workspace, () {
      final credentials = _requirePolicy(() {
        final settings = InputSettingsSnapshot.read(File(config), workspace);
        final snapshot = _snapshot(
          settings,
          (data['environment'] as List).cast<String>(),
          environment,
        );
        if (data['seal'] !=
            _seal(data['key'], data['revision'], settings, snapshot.env)) {
          throw _unavailable;
        }
        settings.requireCurrent(workspace);
        return snapshot.values;
      });
      return accept(credentials);
    });
  }

  static T _requirePolicy<T>(T Function() check) {
    try {
      return check();
    } on FormatException {
      throw _unavailable;
    } on FileSystemException {
      throw _unavailable;
    } on StateError {
      throw _unavailable;
    } on TypeError {
      throw _unavailable;
    }
  }

  static Json _readMetadata(File file, int revision) {
    if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
            FileSystemEntityType.file ||
        !Platform.isWindows && file.statSync().mode & 0x1ff != 0x180) {
      throw _unavailable;
    }
    final data = jsonDecode(file.readAsStringSync());
    if (data is! Json ||
        data['version'] != _version ||
        data['revision'] != revision ||
        data['config'] is! String ||
        data['environment'] is! List ||
        !(data['environment'] as List).every((name) => name is String) ||
        data['key'] is! String ||
        data['seal'] is! String) {
      throw _unavailable;
    }
    return data;
  }

  static File _file(Directory session, String workspace) {
    final root = session.resolveSymbolicLinksSync();
    if (p.equals(root, workspace) || p.isWithin(workspace, root)) {
      throw _unavailable;
    }
    return File(p.join(root, _filename));
  }

  static ({Set<String> values, Map<String, String?> env}) _snapshot(
    InputSettingsSnapshot settings,
    List<String> names,
    Map<String, String> environment,
  ) {
    final values = <String>{};
    final connections = settings.document['connections'];
    if (connections != null && connections is! Json) throw _unavailable;
    for (final connection in (connections as Json? ?? const {}).values) {
      if (connection is! Json) throw _unavailable;
      final credential = connection['credential'];
      if (credential == null) continue;
      if (credential is! Json || credential['key'] is! String)
        throw _unavailable;
      final String key = credential['key'];
      if (key.isNotEmpty) values.add(key);
    }
    final env = {for (final name in names) name: environment[name]};
    values.addAll(
      env.values.whereType<String>().where((value) => value.isNotEmpty),
    );
    return (values: values, env: env);
  }

  static String _seal(
    String key,
    int revision,
    InputSettingsSnapshot settings,
    Map<String, String?> env,
  ) => Hmac(sha256, utf8.encode(key))
      .convert(
        utf8.encode(
          jsonEncode([
            _version,
            revision,
            settings.path,
            settings._resolved,
            settings._contents,
            env,
          ]),
        ),
      )
      .toString();
}
