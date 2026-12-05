import 'package:flutter_agent_harness/runtime.dart';
import 'config.dart';
import 'host.dart';
import 'providers.dart';

Future<void> initialize(Settings config, Input input) async {
  final flags = config.flags,
      t = config.host.terminal,
      env = config.host.environment;
  final quiet =
      flags.containsKey('--non-interactive') ||
      (!t.inputIsTerminal && flags.containsKey('--provider'));
  Future<String> ask(String flag, String title, String fallback) async {
    if (flags.containsKey(flag)) return flags[flag]!;
    if (quiet) return fallback;
    t.write(config.redact('$title [$fallback]: '));
    final line = await input.next();
    if (line == null)
      throw const FormatException('Setup cancelled; nothing changed.');
    return line.trim().isEmpty ? fallback : line.trim();
  }

  final names = providers.keys.toList();
  if (!quiet && !flags.containsKey('--provider')) {
    t.write('Provider:\n');
    for (final (i, n) in names.indexed) t.write('  ${i + 1}. $n\n');
  }
  var provider = await ask(
    '--provider',
    'Choose provider',
    quiet
        ? ''
        : '${1 + names.indexOf(names.firstWhere((n) => (env[defaults(n, env)['apiKeyEnv']] ?? '').isNotEmpty, orElse: () => names.first))}',
  );
  final i = int.tryParse(provider);
  if (i != null && i >= 1 && i <= names.length) provider = names[i - 1];
  final def = defaults(provider, env);
  final model = await ask('--model', 'Model', def['model']);
  String variable;
  while (true) {
    variable = await ask(
      '--api-key-env',
      'API key environment variable',
      def['apiKeyEnv'],
    );
    if (goodVariable(variable) && !env.values.contains(variable)) break;
    if (quiet || flags.containsKey('--api-key-env'))
      throw const FormatException(variableHint);
    t.write('$variableHint\n');
  }
  final credential = env[variable];
  if (credential != null && credential.isNotEmpty)
    config.secrets.add(credential);
  final base = await ask('--base-url', 'Base URL', '');
  final stream = await ask(
    '--stream',
    'Stream responses?',
    def['stream'] ? 'on' : 'off',
  );
  final tier = await ask('--tier', 'Default permission tier', 'safe');
  final name = checkedName(await ask('--name', 'Profile name', provider));
  if (config.profiles.containsKey(name) && !flags.containsKey('--force')) {
    if (quiet)
      throw FormatException(
        'Profile "$name" exists; pass --force to replace it.',
      );
    if ((await ask('', 'Replace profile "$name"?', 'N')).toLowerCase() != 'y')
      throw const FormatException('Nothing changed.');
  }
  final makeDefault =
      flags.containsKey('--default') ||
      (!flags.containsKey('--no-default') &&
          !quiet &&
          ['y', 'yes'].contains(
            (await ask(
              '',
              'Make "$name" the default profile?',
              'Y',
            )).toLowerCase(),
          ));
  final Json profile = {
    'provider': provider,
    'model': model,
    'apiKeyEnv': variable,
    if (base.isNotEmpty) 'baseUrl': base,
    'tier': tier,
    'stream': switch (stream.toLowerCase()) {
      'on' || 'y' || 'yes' => true,
      'off' || 'n' || 'no' => false,
      _ => throw const FormatException('Expected stream on or off.'),
    },
  };
  config.validate(profile);
  config.profiles[name] = {...?config.profiles[name], ...profile}
    ..removeWhere((key, value) => key == 'baseUrl' && base.isEmpty);
  if (makeDefault || config.data['defaultProfile'] == null)
    config.data['defaultProfile'] = name;
  config.save();
  t.write('Saved profile "$name".\n');
  t.write(
    (env[variable] ?? '').isEmpty
        ? 'Set $variable in your shell before running harness.\n'
        : 'Ready. Run harness in a project directory.\n',
  );
}
