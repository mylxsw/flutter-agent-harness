import 'dart:convert';
import 'dart:io';
import 'paths.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/policy.dart';
import 'host.dart';
import 'l10n.dart';
import 'providers.dart';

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
  Json get profiles => data['profiles'];
  late final Lang lang = Lang.detect(host.environment, data['ui']?['language']);
  Settings(this.host, this.flags) {
    final env = host.environment;
    file = File(paths.config);
    data = {'schemaVersion': 1, 'profiles': <String, dynamic>{}};
    if (file.existsSync()) {
      Object? decoded;
      try {
        decoded = jsonDecode(file.readAsStringSync());
      } on FormatException catch (e) {
        throw FormatException('Invalid config JSON at offset ${e.offset}.');
      }
      if (decoded is! Json ||
          decoded['schemaVersion'] != 1 ||
          decoded['profiles'] is! Json)
        throw const FormatException('Invalid config schema or profiles.');
      data.addAll(decoded);
    }
    final policy = data['policy'] ?? {}, ui = data['ui'] ?? {};
    if (policy is! Map || ui is! Map)
      throw const FormatException('Expected policy and ui objects.');
    for (final key in ['passEnv', 'block']) {
      final list = policy[key];
      if (list != null && (list is! List || list.any((v) => v is! String)))
        throw FormatException('policy.$key must be a list of strings.');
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
    for (final entry in profiles.entries) {
      checkedName(entry.key);
      validate(entry.value);
      for (final key in (entry.value as Json).keys.where(
        (k) => ![
          'provider',
          'model',
          'apiKeyEnv',
          'baseUrl',
          'stream',
          'tier',
          'limits',
          'contextWindow',
          'maxOutputTokens',
          'prices',
          'instructionsFile',
        ].contains(k),
      )) {
        warnings.add(
          'config.json: profiles.${entry.key}.$key: unknown field, ignored',
        );
      }
    }
    if (data['defaultProfile'] != null &&
        !profiles.containsKey(data['defaultProfile']))
      throw const FormatException('Unknown default profile.');
    store = Directory(paths.store(data['store']));
    final variables = {
      for (final p in profiles.values) p['apiKeyEnv'],
      for (final k in env.keys)
        if (RegExp(r'_(API_KEY|TOKEN|SECRET)$').hasMatch(k)) k,
    };
    for (final v in variables) {
      final key = env[v];
      if (key != null && key.isNotEmpty) secrets.add(key);
    }
  }
  void validate(dynamic item) {
    if (item is! Json)
      throw const FormatException('Expected a profile object.');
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
        'Plaintext keys are not supported; set apiKeyEnv instead.',
      );
    if (!providers.containsKey(item['provider']))
      throw const FormatException('Unsupported profile provider.');
    if (item['model'] is! String || !RegExp(r'^\S+$').hasMatch(item['model']))
      throw const FormatException('Invalid model ID.');
    if (item.containsKey('apiKeyEnv') && !goodVariable(item['apiKeyEnv']))
      throw const FormatException(variableHint);
    if (item.containsKey('stream') && item['stream'] is! bool)
      throw const FormatException('Expected boolean stream setting.');
    parseTier(item['tier'] ?? 'safe');
    if (item['baseUrl'] != null) {
      final uri = Uri.tryParse(item['baseUrl']);
      if (uri == null ||
          !['http', 'https'].contains(uri.scheme) ||
          uri.host.isEmpty)
        throw const FormatException('Invalid base URL.');
    }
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
  }

  String redact(String s) {
    for (final key in secrets) {
      s = s.replaceAll(key, '[redacted]');
    }
    return s;
  }

  Json displayProfile(Json stored) {
    final effective = {
      ...defaults(stored['provider'], host.environment),
      ...stored,
    };
    final uri = Uri.parse(effective['baseUrl']);
    return {
      for (final k in ['provider', 'model', 'tier', 'stream', 'apiKeyEnv'])
        k: effective[k],
      'apiKeySet': (host.environment[effective['apiKeyEnv']] ?? '').isNotEmpty,
      'endpoint': safeUrl(effective['baseUrl']),
      'endpointKind':
          uri.origin == Uri.parse(providers[stored['provider']]!.$2).origin
          ? 'native'
          : 'gateway',
    };
  }

  String show({Json? active}) => redact(
    const JsonEncoder.withIndent('  ').convert({
      'configFile': file.path,
      'configFileSource': configSource,
      'store': store.path,
      'storeSource': storeSource,
      'defaultProfile': data['defaultProfile'],
      if (active != null) 'active': active,
      'warnings': warnings,
      'profiles': {
        for (final e in profiles.entries) e.key: displayProfile(e.value),
      },
    }),
  );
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
    if (containsCredential(data))
      throw const FormatException(
        'A profile field contains a credential value. Use the environment variable name.',
      );

    file.parent.createSync(recursive: true);
    final temp = File('${file.path}.${newId()}.tmp');
    try {
      temp.writeAsStringSync('$serialized\n', flush: true);
      temp.renameSync(file.path);
    } finally {
      if (temp.existsSync()) temp.deleteSync();
    }
  }
}

String safeUrl(String raw) {
  final uri = Uri.parse(raw);
  return '${uri.origin}${uri.path}${uri.hasQuery ? '?[redacted]' : ''}';
}
