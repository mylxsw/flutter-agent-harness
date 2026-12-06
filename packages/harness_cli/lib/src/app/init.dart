import 'package:flutter_agent_harness/runtime.dart';
import 'config.dart';
import 'host.dart';
import 'l10n.dart';
import 'providers.dart';

/// [setupFlags] replaces the command's flags; the first-run prompt passes
/// none so options meant for the session (`--tier yolo`) are not saved.
Future<void> initialize(
  Settings config,
  Input input, {
  Map<String, String>? setupFlags,
}) async {
  final flags = setupFlags ?? config.flags,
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

  var l = config.lang;
  final ui = config.data['ui'];
  if (!quiet && (ui is! Map || ui['language'] == null)) {
    final answer = (await ask(
      '',
      'Language / 界面语言 (en, zh)',
      l.zh ? 'zh' : 'en',
    )).toLowerCase();
    final zh = answer.startsWith('zh') || answer == '中文' || answer == 'cn';
    if (!zh && !answer.startsWith('en'))
      throw const FormatException('Expected en or zh.');
    config.data['ui'] = {...?(ui as Map?), 'language': zh ? 'zh' : 'en'};
    l = zh ? Lang.chinese : Lang.en;
  }
  final names = providers.keys.toList();
  if (!quiet && !flags.containsKey('--provider')) {
    t.write(l('Provider:\n', '模型服务商：\n'));
    for (final (i, n) in names.indexed) {
      final set = (env[defaults(n, env)['apiKeyEnv']] ?? '').isNotEmpty;
      t.write(
        '  ${i + 1}. $n${set ? l('  (${defaults(n, env)['apiKeyEnv']} is set)', '  （已设置 ${defaults(n, env)['apiKeyEnv']}）') : ''}\n',
      );
    }
  }
  var provider = await ask(
    '--provider',
    l('Choose provider', '选择服务商'),
    quiet
        ? ''
        : '${1 + names.indexOf(names.firstWhere((n) => (env[defaults(n, env)['apiKeyEnv']] ?? '').isNotEmpty, orElse: () => names.first))}',
  );
  final i = int.tryParse(provider);
  if (i != null && i >= 1 && i <= names.length) provider = names[i - 1];
  final def = defaults(provider, env);
  final model = await ask('--model', l('Model', '模型'), def['model']);
  String variable;
  while (true) {
    variable = await ask(
      '--api-key-env',
      l('API key environment variable', 'API key 所在的环境变量名（不是 key 本身）'),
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
  final base = await ask(
    '--base-url',
    l('Base URL (Enter for the official endpoint)', 'Base URL（回车使用官方地址）'),
    '',
  );
  final stream = await ask(
    '--stream',
    l('Stream responses?', '流式输出？(on/off)'),
    def['stream'] ? 'on' : 'off',
  );
  final tier = await ask(
    '--tier',
    l(
      'Default permission tier (safe, semi_auto, yolo)',
      '默认权限档（safe 每次都问 / semi_auto 写文件不问 / yolo 全部不问）',
    ),
    'safe',
  );
  final name = checkedName(
    await ask('--name', l('Profile name', '配置名称'), provider),
  );
  if (config.profiles.containsKey(name) && !flags.containsKey('--force')) {
    if (quiet)
      throw FormatException(
        'Profile "$name" exists; pass --force to replace it.',
      );
    if ((await ask(
          '',
          l('Replace profile "$name"?', '替换已有配置 "$name"？'),
          'N',
        )).toLowerCase() !=
        'y')
      throw const FormatException('Nothing changed.');
  }
  final makeDefault =
      flags.containsKey('--default') ||
      (!flags.containsKey('--no-default') &&
          !quiet &&
          ['y', 'yes'].contains(
            (await ask(
              '',
              l('Make "$name" the default profile?', '把 "$name" 设为默认配置？'),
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
  t.write(l('Saved profile "$name".\n', '已保存配置 "$name"。\n'));
  t.write(
    (env[variable] ?? '').isEmpty
        ? l(
            'Set $variable in your shell before running harness, for example: export $variable=...\n',
            '运行 harness 前请先在 shell 里设置 $variable，例如：export $variable=...\n',
          )
        : l(
            'Ready. Run harness in a project directory.\n',
            '完成。在项目目录里运行 harness 即可开始。\n',
          ),
  );
}
