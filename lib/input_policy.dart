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

/// Non-secret references supplied by the receiving CLI. The policy seal also
/// checks the effective values so a missing or different sender environment
/// cannot silently weaken the policy.
typedef InputPolicySource = ({
  File configuration,
  Iterable<String> environmentNames,
  Map<String, String> environment,
  Iterable<String> credentials,
});

class InputPolicy {
  static const event = 'inputPolicyBound';
  static const _filename = 'input-policy.json';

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
      final settings = source();
      final target = _file(session, workspace);
      final config = p.normalize(p.absolute(settings.configuration.path));
      final names = settings.environmentNames.toSet().toList()..sort();
      final snapshot = _snapshot(
        config,
        workspace,
        names,
        settings.environment,
      );
      final expected = settings.credentials
          .where((value) => value.isNotEmpty)
          .toSet();
      if (expected.length != snapshot.values.length ||
          !expected.containsAll(snapshot.values))
        throw _unavailable;
      if (prior?['mode'] == 'bound') {
        try {
          final data = _readMetadata(target, prior!['sequence'] as int);
          if (data['config'] == config &&
              jsonEncode(data['environment']) == jsonEncode(names) &&
              data['seal'] ==
                  _seal(data['key'], data['revision'], config, snapshot)) {
            return;
          }
        } on Exception {
          // A live receiver can replace expired or missing metadata.
        }
      }
      final revision = writer.length + 1;
      writer.record({'type': event, 'mode': 'bound'});
      final key = newId() + newId();
      final metadata = {
        'revision': revision,
        'config': config,
        'environment': names,
        'key': key,
        'seal': _seal(key, revision, config, snapshot),
      };
      final temp = File('${target.path}.${newId()}');
      try {
        temp.createSync(exclusive: true);
        restrictPrivateFile(temp);
        temp.writeAsStringSync(jsonEncode(metadata), flush: true);
        temp.renameSync(target.path);
      } finally {
        if (temp.existsSync()) temp.deleteSync();
      }
    } on Exception {
      // Preserve live input and prevent use of a stale offline policy.
      if (prior?['mode'] != 'unavailable') {
        writer.record({'type': event, 'mode': 'unavailable'});
      }
    }
  }

  static Set<String> load(
    Directory session,
    List<Json> rows,
    Map<String, String> environment,
  ) {
    final binding = rows.where((row) => row['type'] == event).lastOrNull;
    if (binding?['mode'] == 'unconfigured' ||
        binding == null && !rows.any((row) => row['type'] == 'runStarted')) {
      return {};
    }
    if (binding?['mode'] != 'bound') throw _unavailable;
    try {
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
      final file = _file(session, workspace);
      final data = _readMetadata(file, binding!['sequence'] as int);
      final String config = data['config'];
      final snapshot = _snapshot(
        config,
        workspace,
        (data['environment'] as List).cast<String>(),
        environment,
      );
      if (data['seal'] !=
          _seal(data['key'], data['revision'], config, snapshot)) {
        throw _unavailable;
      }
      return snapshot.values;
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

  static ({
    String? contents,
    String? resolved,
    Set<String> values,
    Map<String, String?> env,
  })
  _snapshot(
    String config,
    String workspace,
    List<String> names,
    Map<String, String> environment,
  ) {
    if (!p.isAbsolute(config) ||
        p.equals(config, workspace) ||
        p.isWithin(workspace, config)) {
      throw _unavailable;
    }
    final source = File(config);
    String? contents, resolved;
    final values = <String>{};
    if (FileSystemEntity.typeSync(config, followLinks: false) !=
        FileSystemEntityType.notFound) {
      resolved = source.resolveSymbolicLinksSync();
      if (p.equals(resolved, workspace) || p.isWithin(workspace, resolved))
        throw _unavailable;
      contents = source.readAsStringSync();
      final document = jsonDecode(contents);
      if (document is! Json) throw _unavailable;
      final connections = document['connections'];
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
    }
    final env = {for (final name in names) name: environment[name]};
    values.addAll(
      env.values.whereType<String>().where((value) => value.isNotEmpty),
    );
    return (contents: contents, resolved: resolved, values: values, env: env);
  }

  static String _seal(
    String key,
    int revision,
    String config,
    ({
      String? contents,
      String? resolved,
      Set<String> values,
      Map<String, String?> env,
    })
    snapshot,
  ) => Hmac(sha256, utf8.encode(key))
      .convert(
        utf8.encode(
          jsonEncode([
            revision,
            config,
            snapshot.resolved,
            snapshot.contents,
            snapshot.env,
          ]),
        ),
      )
      .toString();
}
