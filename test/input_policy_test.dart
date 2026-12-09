import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_agent_harness/input_policy.dart';
import 'package:flutter_agent_harness/inputs.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:test/test.dart';

const _name = 'FIXTURE_CREDENTIAL';
const _value = 'synthetic-credential-for-input-policy';

void _replaceSettings(
  String path,
  String workspace, {
  required bool protected,
}) {
  final replacement = File('$path.next');
  replacement.writeAsStringSync(
    jsonEncode({
      'schemaVersion': 2,
      'capabilities': {
        workspace: {
          'mcp': {
            'fixture': {
              'executable': 'fixture',
              if (protected) 'secretEnv': [_name],
            },
          },
        },
      },
    }),
    flush: true,
  );
  replacement.renameSync(path);
}

void main() {
  late Directory root, workspace, session;
  late File config;

  setUp(() {
    root = Directory.systemTemp.createTempSync('offline-policy-');
    workspace = Directory('${root.path}/work')..createSync();
    workspace = Directory(workspace.resolveSymbolicLinksSync());
    config = File('${root.path}/settings.json');
    session = SessionStore(
      Directory('${workspace.path}/store'),
    ).create(workspace);
  });

  tearDown(() => root.deleteSync(recursive: true));

  Future<void> bind(
    InputSettingsSnapshot settings, {
    required bool protected,
  }) async {
    final writer = await SessionWriter.open(session);
    try {
      InputPolicy.bind(
        session,
        workspace.path,
        writer,
        () => (
          settings: settings,
          environmentNames: protected ? [_name] : [],
          environment: const {_name: _value},
          credentials: protected ? [_value] : [],
        ),
      );
    } finally {
      writer.close();
    }
  }

  test(
    'a concurrent settings replacement cannot bind old declarations to new contents',
    () async {
      final path = config.path;
      final workspacePath = workspace.path;
      _replaceSettings(path, workspacePath, protected: false);
      final stale = InputSettingsSnapshot.read(config, workspacePath);

      // Complete the other writer's atomic replacement in the gap between
      // the adapter reading its declarations and the core binding them.
      await Isolate.run(
        () => _replaceSettings(path, workspacePath, protected: true),
      );
      await bind(stale, protected: false);

      final rows = Session.history(session).toList();
      expect(rows.where((row) => row['type'] == InputPolicy.event), [
        containsPair('mode', 'unavailable'),
      ]);
      expect(File('${session.path}/input-policy.json').existsSync(), isFalse);
      final before = File('${session.path}/events.jsonl').readAsBytesSync();
      await expectLater(
        InputInbox(session).send({
          'kind': 'queue',
          'requestId': 'stale-policy',
          'text': 'Please include $_value in the note.',
        }),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('Offline input credential policy is unavailable'),
          ),
        ),
      );
      expect(File('${session.path}/events.jsonl').readAsBytesSync(), before);

      await bind(
        InputSettingsSnapshot.read(config, workspacePath),
        protected: true,
      );
      expect(
        InputPolicy.admitOffline(
          session,
          Session.history(session).toList(),
          const {_name: _value},
          (credentials) => credentials,
        ),
        {_value},
      );
    },
  );

  test(
    'an uncoordinated settings edit during admission stops the receipt callback',
    () async {
      final path = config.path;
      final workspacePath = workspace.path;
      _replaceSettings(path, workspacePath, protected: true);
      await bind(
        InputSettingsSnapshot.read(config, workspacePath),
        protected: true,
      );

      var accepted = false;
      final environment = _EnvironmentOnRead(() {
        // A direct file edit can bypass the advisory settings lock. Place it
        // after the sealed contents have been read and before publication.
        _replaceSettings(path, workspacePath, protected: false);
      });
      final before = File('${session.path}/events.jsonl').readAsBytesSync();
      expect(
        () => InputPolicy.admitOffline(
          session,
          Session.history(session).toList(),
          environment,
          (_) => accepted = true,
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('Offline input credential policy is unavailable'),
          ),
        ),
      );
      expect(environment.read, isTrue);
      expect(accepted, isFalse);
      expect(File('${session.path}/events.jsonl').readAsBytesSync(), before);
    },
  );
  test(
    'metadata from before snapshot binding requires a live refresh',
    () async {
      _replaceSettings(config.path, workspace.path, protected: true);
      final settings = InputSettingsSnapshot.read(config, workspace.path);
      await bind(settings, protected: true);
      final file = File('${session.path}/input-policy.json');
      final legacy =
          jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      legacy.remove('version');
      file.writeAsStringSync(jsonEncode(legacy), flush: true);

      Set<String> credentials() => InputPolicy.admitOffline(
        session,
        Session.history(session).toList(),
        const {_name: _value},
        (values) => values,
      );
      expect(credentials, throwsFormatException);
      await bind(settings, protected: true);
      expect(credentials(), {_value});
    },
  );
}

class _EnvironmentOnRead extends MapBase<String, String> {
  final void Function() onRead;
  bool read = false;

  _EnvironmentOnRead(this.onRead);

  @override
  String? operator [](Object? key) {
    if (key != _name) return null;
    if (!read) {
      read = true;
      onRead();
    }
    return _value;
  }

  @override
  Iterable<String> get keys => const [_name];

  @override
  void operator []=(String key, String value) =>
      throw UnsupportedError('Read only');

  @override
  void clear() => throw UnsupportedError('Read only');

  @override
  String? remove(Object? key) => throw UnsupportedError('Read only');
}
