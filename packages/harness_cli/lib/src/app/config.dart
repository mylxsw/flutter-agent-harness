import 'dart:convert';
import 'dart:io';
import 'paths.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/policy.dart';
import 'host.dart';
import 'l10n.dart';
import 'providers.dart';
import 'catalog.dart';

bool goodVariable(String s) =>
    RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$').hasMatch(s) &&
    !RegExp(r'^(sk[-_]|AIza|xai-|ghp_)').hasMatch(s) &&
    !(s.length > 40 && s.contains(RegExp('[0-9]')));

const variableHint =
    'That looks like a key, not a variable name. Enter the NAME of the environment variable that holds your key.';
String checkedName(String s) {
  if (!RegExp(r'^[a-z0-9][a-z0-9._-]{0,31}$').hasMatch(s))
    throw const FormatException('Invalid profile name.');
  return s;
}

class Settings {
  final HarnessHost host;
  late final paths = UserPaths(host.os, host.cwd.path, host.environment, flags);
  final Map<String, String> flags;
  late final File file;
  late final Directory store;
  late final Json data;
  final secrets = <String>{};
  final warnings = <String>[];
  final pendingConnections = <String>{};
  String? _original;

  /// The file as it was read, when it still used schema 1. It is copied to
  /// `config.v1.json` the first time the upgraded file is written.
  String? legacy;

  /// Where [legacy] was saved, once it has been.
  String? backup;
  String get configSource => flags.containsKey('--config')
      ? 'flag'
      : host.environment.containsKey('HARNESS_CONFIG')
      ? 'environment'
      : 'default';
  String get storeSource => flags.containsKey('--store')
      ? 'flag'
      : host.environment.containsKey('HARNESS_STORE')
      ? 'environment'
      : data.containsKey('store')
      ? 'config'
      : 'default';
  Json get connections => data['connections'];
  Json get aliases => data['aliases'];

  /// Per-model overrides, keyed by `connection/model`.
  Json get modelSettings => data['models'];
  List<String> get favorites => (data['favorites'] as List).cast<String>();
  String? get defaultModel => data['defaultModel'];

  /// The tier a session starts with unless a model or flag says otherwise:
  /// how far this project is trusted, which does not depend on the model.
  String get defaultTier => parseTier(data['policy']?['defaultTier'] ?? 'safe');

  /// Writes a schema 1 file in the current schema, keeping the original as
  /// `config.v1.json`. Returns whether anything was upgraded.
  bool upgrade() {
    if (legacy == null) return false;
    save();
    return true;
  }

  Lang get lang => Lang.detect(host.environment, data['ui']?['language']);
  Settings(this.host, this.flags) {
    file = File(paths.config);
    data = {
      'schemaVersion': 2,
      'connections': <String, dynamic>{},
      'aliases': <String, dynamic>{},
      'models': <String, dynamic>{},
      'favorites': <String>[],
    };
    if (file.existsSync()) {
      final text = _original = file.readAsStringSync();
      Object? decoded;
      try {
        decoded = jsonDecode(text);
      } on FormatException catch (e) {
        throw FormatException('Invalid config JSON at offset ${e.offset}.');
      }
      if (decoded is! Json)
        throw const FormatException('Invalid config schema.');
      if (decoded['schemaVersion'] == 1) {
        if (decoded['profiles'] is! Json)
          throw const FormatException('Invalid config schema or profiles.');
        legacy = text;
        decoded = migrate(decoded);
      } else if (decoded['schemaVersion'] != 2) {
        throw const FormatException('Invalid config schema version.');
      }
      for (final key in ['connections', 'aliases', 'models']) {
        if ((decoded[key] ?? <String, dynamic>{}) is! Json)
          throw FormatException('Expected $key to be an object.');
      }
      final favorites = decoded['favorites'] ?? [];
      if (favorites is! List || favorites.any((v) => v is! String))
        throw const FormatException('favorites must be a list of strings.');
      if (decoded['defaultModel'] != null && decoded['defaultModel'] is! String)
        throw const FormatException('defaultModel must be a string.');
      data.addAll({
        ...decoded,
        'schemaVersion': 2,
        'connections': Json.from(decoded['connections'] ?? {}),
        'aliases': Json.from(decoded['aliases'] ?? {}),
        'models': Json.from(decoded['models'] ?? {}),
        'favorites': [...favorites.cast<String>()],
      });
      data.remove('profiles');
      data.remove('defaultProfile');
    }
    final policy = data['policy'] ?? {}, ui = data['ui'] ?? {};
    if (policy is! Map || ui is! Map)
      throw const FormatException('Expected policy and ui objects.');
    for (final key in ['passEnv', 'block']) {
      final list = policy[key];
      if (list != null && (list is! List || list.any((v) => v is! String)))
        throw FormatException('policy.$key must be a list of strings.');
    }
    if (policy['defaultTier'] != null) {
      if (policy['defaultTier'] is! String)
        throw const FormatException('policy.defaultTier must be a tier name.');
      parseTier(policy['defaultTier']);
    }
    final arm = ui['approvalArmMs'] ?? 400;
    if (arm is! int ||
        arm < 0 ||
        arm > 2000 ||
        (ui.containsKey('ascii') && ui['ascii'] is! bool))
      throw const FormatException('Invalid UI configuration.');
    final preview = ui['diffPreviewLines'] ?? 40;
    if (!['auto', 'plain'].contains(ui['mode'] ?? 'auto') ||
        preview is! int ||
        preview < 5 ||
        preview > 1000 ||
        !['auto', 'never', 'always'].contains(ui['color'] ?? 'auto') ||
        !['auto', 'zh', 'en'].contains(ui['language'] ?? 'auto'))
      throw const FormatException('Invalid UI configuration.');
    if (data['store'] != null &&
        (data['store'] is! String ||
            !(paths.ctx.isAbsolute(data['store']) ||
                data['store'].startsWith('~/'))))
      throw const FormatException(
        'Configured store must be absolute or start with ~/.',
      );
    for (final entry in connections.entries) {
      checkedName(entry.key);
      validateConnection(entry.value, entry.key);
    }
    for (final entry in modelSettings.entries) {
      if (!RegExp(r'^[^/\s]+/\S+$').hasMatch(entry.key))
        throw const FormatException(
          'models keys must be CONNECTION/MODEL with no spaces.',
        );
      validateOverrides(entry.value, 'models.${entry.key}');
    }
    for (final entry in aliases.entries) {
      checkedName(entry.key);
      final alias = entry.value;
      if (alias is! Json ||
          alias['model'] is! String ||
          !RegExp(r'^[^/\s]+/\S+$').hasMatch(alias['model']))
        throw FormatException(
          'aliases.${entry.key}.model must be CONNECTION/MODEL.',
        );
      validateOverrides(alias, 'aliases.${entry.key}', extra: const ['model']);
    }
    store = Directory(paths.store(data['store']));
    for (final c in connections.values) {
      final key = host.environment[c['apiKeyEnv']];
      if (key != null && key.isNotEmpty) secrets.add(key);
      if (c['credential'] case final Json credential) {
        secrets.add(credential['key']);
      }
    }
    if (connections.values.any((c) => c['credential'] != null)) {
      checkPrivateLocation();
      if (!Platform.isWindows && file.statSync().mode & 0x1ff != 0x180) {
        throw const FormatException(
          'The config containing API keys must have mode 0600.',
        );
      }
    }
  }

  /// Turns a schema 1 file, where each named profile carried its own
  /// endpoint and key variable, into connections and aliases. Profiles that
  /// share an endpoint and key variable share one connection; each profile
  /// name keeps working as an alias.
  Json migrate(Json v1) {
    final connections = <String, dynamic>{}, aliases = <String, dynamic>{};
    final keys = <String, String>{};
    for (final MapEntry(key: name, value: profile)
        in (v1['profiles'] as Json).entries) {
      checkedName(name);
      validate(profile);
      for (final key in (profile as Json).keys.where(
        (k) => ![
          'provider',
          'model',
          'apiKeyEnv',
          'baseUrl',
          ...overrideFields,
        ].contains(k),
      )) {
        warnings.add(
          'config.json: profiles.$name.$key: unknown field, ignored',
        );
      }
      final provider = profile['provider'] as String;
      final d = defaults(provider);
      final base = profile['baseUrl'] as String? ?? d['baseUrl'] as String;
      final variable = profile['apiKeyEnv'] as String?;
      final identity = '$provider $base ${variable ?? ''}';
      final connection = keys[identity] ??=
          base == d['baseUrl'] && !connections.containsKey(provider)
          ? provider
          : suggestName(base, {...providers.keys, ...connections.keys});
      connections[connection] = <String, dynamic>{
        'protocol': provider,
        'baseUrl': base,
        'apiKeyEnv': ?variable,
      };
      aliases[name] = <String, dynamic>{
        'model': '$connection/${profile['model']}',
        for (final k in overrideFields)
          if (profile.containsKey(k)) k: profile[k],
      };
    }
    final defaultProfile = v1['defaultProfile'];
    if (defaultProfile != null && !aliases.containsKey(defaultProfile))
      throw const FormatException('Unknown default profile.');
    // The tier is about trusting this project, not about a model, so it
    // becomes policy.defaultTier. Only when every profile agreed, though:
    // otherwise each alias keeps its own and no model gains permissions.
    final tiers = {
      for (final a in aliases.values) parseTier((a as Map)['tier'] ?? 'safe'),
    };
    String? tier;
    if (tiers.length == 1) {
      tier = tiers.single == 'safe' ? null : tiers.single;
      for (final a in aliases.values) {
        (a as Map).remove('tier');
      }
    }
    final policy = v1['policy'];
    return {
      ...v1,
      if (tier != null)
        'policy': {...?(policy is Map ? policy : null), 'defaultTier': tier},
      'connections': connections,
      'aliases': aliases,
      'favorites': aliases.keys.toList(),
      'defaultModel': ?defaultProfile,
    };
  }

  void validateConnection(Object? item, String name) {
    if (item is! Json)
      throw const FormatException('Expected a connection object.');
    rejectPlaintext(item);
    if (item['protocol'] is! String ||
        !providers.containsKey(canonicalProtocol(item['protocol'])))
      throw FormatException(
        'connections.$name.protocol must be one of ${providers.keys.join(', ')}.',
      );
    if (item['baseUrl'] is! String) {
      throw FormatException('connections.$name.baseUrl is required.');
    }
    final uri = Uri.tryParse(item['baseUrl']);
    if (uri == null ||
        !['http', 'https'].contains(uri.scheme) ||
        uri.host.isEmpty)
      throw const FormatException('Invalid base URL.');
    final variable = item['apiKeyEnv'];
    if (variable != null &&
        (variable is! String ||
            !goodVariable(variable) ||
            credential(variable)))
      throw const FormatException(variableHint);
    final stored = item['credential'];
    if (stored != null &&
        (stored is! Json ||
            stored['key'] is! String ||
            !validApiKey(stored['key']) ||
            stored['revision'] is! String ||
            !RegExp(r'^[a-f0-9-]+$').hasMatch(stored['revision']) ||
            stored['protocol'] is! String ||
            stored['baseUrl'] is! String)) {
      throw const FormatException('Invalid stored API key configuration.');
    }
    if (item.containsKey('noAuth') && item['noAuth'] is! bool ||
        item['noAuth'] == true && (variable != null || stored != null) ||
        variable != null && stored != null) {
      throw const FormatException(
        'Choose one authentication method per connection.',
      );
    }
    if (!['auto', 'off', null].contains(item['discovery']))
      throw FormatException('connections.$name.discovery must be auto or off.');
    if (item.containsKey('stream') && item['stream'] is! bool)
      throw const FormatException('Expected boolean stream setting.');
    final models = item['models'];
    if (models != null &&
        (models is! List ||
            models.any((m) => m is! String || !RegExp(r'^\S+$').hasMatch(m))))
      throw FormatException('connections.$name.models must be model IDs.');
    for (final key in item.keys.where(
      (k) => ![
        'protocol',
        'baseUrl',
        'apiKeyEnv',
        'credential',
        'noAuth',
        'discovery',
        'stream',
        'models',
      ].contains(k),
    )) {
      warnings.add(
        'config.json: connections.$name.$key: unknown field, ignored',
      );
    }
  }

  void rejectPlaintext(Json item) {
    if (item.keys.any(
      (k) => [
        'apikey',
        'api_key',
        'token',
        'secret',
        'key',
      ].contains(k.toLowerCase()),
    ))
      throw const FormatException(
        'Use harness init or /connect to enter an API key.',
      );
  }

  /// A schema 1 profile: a provider, a model and optional overrides.
  void validate(dynamic item) {
    if (item is! Json)
      throw const FormatException('Expected a profile object.');
    rejectPlaintext(item);
    if (!providers.containsKey(item['provider']))
      throw const FormatException('Unsupported profile provider.');
    if (item['model'] is! String || !RegExp(r'^\S+$').hasMatch(item['model']))
      throw const FormatException('Invalid model ID.');
    if (item.containsKey('apiKeyEnv') &&
        (item['apiKeyEnv'] is! String || !goodVariable(item['apiKeyEnv'])))
      throw const FormatException(variableHint);
    if (item['baseUrl'] != null) {
      final uri = Uri.tryParse(item['baseUrl']);
      if (uri == null ||
          !['http', 'https'].contains(uri.scheme) ||
          uri.host.isEmpty)
        throw const FormatException('Invalid base URL.');
    }
    validateOverrides(
      item,
      'profile',
      extra: const ['provider', 'model', 'apiKeyEnv', 'baseUrl'],
    );
  }

  void validateOverrides(
    Object? item,
    String where, {
    List<String> extra = const [],
  }) {
    if (item is! Json)
      throw FormatException('Expected $where to be an object.');
    rejectPlaintext(item);
    if (item.containsKey('stream') && item['stream'] is! bool)
      throw const FormatException('Expected boolean stream setting.');
    parseTier(item['tier'] ?? 'safe');
    if (item['instructionsFile'] != null && item['instructionsFile'] is! String)
      throw const FormatException('instructionsFile must be a path.');
    for (final v in [
      item['maxOutputTokens'],
      item['contextWindow'],
      item['limits']?['turnTokens'],
    ]) {
      if (v != null && (v is! int || v <= 0))
        throw const FormatException('Token limits must be positive integers.');
    }
    final prices = item['prices'];
    if (prices != null &&
        (prices is! Map ||
            prices['currency'] is! String ||
            [
              'inputPerMillion',
              'outputPerMillion',
            ].any((k) => prices[k] is! num || prices[k] < 0)))
      throw const FormatException('Invalid profile prices.');
    final cost = item['limits']?['turnCost'];
    if (cost != null && (cost is! num || cost <= 0))
      throw const FormatException('Cost limits must be positive.');
    if (item['limits']?['turnCost'] != null && item['prices'] == null)
      throw const FormatException('Cost limits require prices.');
    if (where != 'profile') {
      for (final key in item.keys.where(
        (k) => !overrideFields.contains(k) && !extra.contains(k),
      )) {
        warnings.add('config.json: $where.$key: unknown field, ignored');
      }
    }
  }

  bool credential(String s) => s.isNotEmpty && secrets.contains(s);

  /// An opaque revision invalidates catalog checks when a key is changed.
  /// Binding the key to the URL and protocol also protects hand-edited files.
  void setKey(Json connection, String key) {
    connection.remove('apiKeyEnv');
    connection.remove('credential');
    connection.remove('noAuth');
    if (key.isEmpty) {
      connection['noAuth'] = true;
    } else {
      checkPrivateLocation();
      secrets.add(key);
      connection['credential'] = {
        'key': key,
        'revision': newId(),
        'protocol': canonicalProtocol(connection['protocol']),
        'baseUrl': connection['baseUrl'],
      };
    }
  }

  void checkPrivateLocation() {
    if (FileSystemEntity.typeSync(file.path, followLinks: false) ==
        FileSystemEntityType.link) {
      throw const FormatException(
        'Use a private config file that is not a symlink.',
      );
    }
    var dir = file.parent;
    while (!dir.existsSync() && dir.parent.path != dir.path) {
      dir = dir.parent;
    }
    dir = Directory(dir.resolveSymbolicLinksSync());
    while (true) {
      final git = paths.ctx.join(dir.path, '.git');
      if (paths.ctx.basename(dir.path) == '.git' ||
          FileSystemEntity.typeSync(git, followLinks: false) !=
              FileSystemEntityType.notFound) {
        throw const FormatException(
          'Store API keys in a user config outside the Git checkout.',
        );
      }
      if (dir.parent.path == dir.path) break;
      dir = dir.parent;
    }
  }

  String redact(String s) {
    for (final key in secrets) {
      s = s.replaceAll(key, '[redacted]');
    }
    return s;
  }

  Json displayConnection(Connection c) => {
    'protocol': c.protocol,
    'endpoint': safeUrl(c.baseUrl),
    'endpointKind': c.kind,
    'apiKeyEnv': c.apiKeyEnv,
    'authentication': c.auth,
    'apiKeySet': c.ready(host.environment),
    'discovery': c.discovery ? 'auto' : 'off',
    if (c.builtin) 'builtin': true,
    if (c.models.isNotEmpty) 'models': c.models,
  };

  String show({Json? active}) {
    final catalog = Catalog(this);
    return redact(
      const JsonEncoder.withIndent('  ').convert({
        'configFile': file.path,
        'configFileSource': configSource,
        'store': store.path,
        'storeSource': storeSource,
        'defaultModel': defaultModel,
        if (active != null) 'active': active,
        'warnings': warnings,
        'connections': {
          for (final c in catalog.visible()) c.name: displayConnection(c),
        },
        'aliases': aliases,
        'favorites': favorites,
        'models': modelSettings,
      }),
    );
  }

  void save() {
    final serialized = const JsonEncoder.withIndent('  ').convert(data);
    bool containsCredential(Object? value) => switch (value) {
      String text => redact(text) != text,
      Map fields => fields.entries.any(
        (e) => containsCredential(e.key) || containsCredential(e.value),
      ),
      Iterable items => items.any(containsCredential),
      _ => false,
    };
    final public = {
      ...data,
      'connections': {
        for (final MapEntry(:key, :value) in connections.entries)
          key: Json.from(value)..remove('credential'),
      },
    };
    if (containsCredential(public))
      throw const FormatException(
        'A configuration field contains an API key. Use the hidden key prompt.',
      );

    file.parent.createSync(recursive: true);
    if (legacy != null && backup == null) {
      final copy = File(paths.ctx.join(file.parent.path, 'config.v1.json'));
      if (!copy.existsSync()) copy.writeAsStringSync(legacy!);
      backup = copy.path;
    }
    final hasKeys = connections.values.any((c) => c['credential'] != null);
    if (hasKeys) checkPrivateLocation();
    final lock = File('${file.path}.lock').openSync(mode: FileMode.append);
    try {
      lock.lockSync(FileLock.blockingExclusive);
      final current = file.existsSync() ? file.readAsStringSync() : null;
      if (current != _original) {
        throw const FormatException(
          'Config changed in another process. Restart harness and try again.',
        );
      }
      final tempDir = file.parent.createTempSync('.harness-config-');
      try {
        final temp = File(paths.ctx.join(tempDir.path, 'config.json'));
        temp.createSync(exclusive: true);
        if (hasKeys || !Platform.isWindows) _makePrivate(temp);
        final contents = '$serialized\n';
        temp.writeAsStringSync(contents, flush: true);
        temp.renameSync(file.path);
        _original = contents;
        legacy = null;
      } finally {
        tempDir.deleteSync(recursive: true);
      }
    } finally {
      lock.closeSync();
    }
  }

  void _makePrivate(File temp) {
    if (!Platform.isWindows) {
      if (Process.runSync('/bin/chmod', ['600', temp.path]).exitCode == 0) {
        return;
      }
    } else if (Platform.environment['SystemRoot'] case final root?) {
      // A newly created Windows file can already have explicit grants.
      // Replace the entire access list before writing any credential bytes.
      const script = r"""
$ErrorActionPreference = 'Stop'
$path = $env:HARNESS_PRIVATE_TEMP
$sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
$section = [System.Security.AccessControl.AccessControlSections]::Access
$acl = [System.Security.AccessControl.FileSecurity]::new()
$acl.SetSecurityDescriptorSddlForm("D:P(A;;FA;;;$($sid.Value))", $section)
[System.IO.File]::SetAccessControl($path, $acl)
$written = [System.IO.File]::GetAccessControl($path, $section)
$rules = $written.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])
if (!$written.AreAccessRulesProtected -or $rules.Count -ne 1) { exit 1 }
$rule = $rules[0]
if ($rule.IdentityReference.Value -ne $sid.Value -or
    $rule.AccessControlType -ne 'Allow' -or
    $rule.FileSystemRights -ne 'FullControl') { exit 1 }
""";
      final executable = paths.ctx.join(
        root,
        'System32',
        'WindowsPowerShell',
        'v1.0',
        'powershell.exe',
      );
      final encoded = base64Encode([
        for (final unit in script.codeUnits) ...[unit & 0xff, unit >> 8],
      ]);
      final result = Process.runSync(
        executable,
        ['-NoProfile', '-NonInteractive', '-EncodedCommand', encoded],
        environment: {'HARNESS_PRIVATE_TEMP': temp.path},
      );
      if (result.exitCode == 0) return;
    }
    throw const FormatException('Could not make the user config private.');
  }

  /// Adds [spec] to the favorites, once.
  void favor(String spec) {
    if (!favorites.contains(spec)) data['favorites'] = [...favorites, spec];
  }
}

bool validApiKey(String key) =>
    key.isNotEmpty && key.codeUnits.every((c) => c >= 0x21 && c <= 0x7e);

String safeUrl(String raw) {
  final uri = Uri.parse(raw);
  return '${uri.origin}${uri.path}${uri.hasQuery ? '?[redacted]' : ''}';
}
