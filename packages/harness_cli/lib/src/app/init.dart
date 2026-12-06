import 'dart:async';
import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/policy.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'catalog.dart';
import 'config.dart';
import 'host.dart';
import 'l10n.dart';
import 'providers.dart';

/// One row of a choice list. Headings group the rows below them and cannot
/// be chosen.
class Choice {
  final String label, value, detail;
  final bool heading;

  /// A key that picks this row at once, such as `L` for the language.
  final String? key;
  const Choice(
    this.label,
    this.value, {
    this.detail = '',
    this.heading = false,
    this.key,
  });
}

/// What the setup flows need from a screen: the full-screen UI answers with
/// overlays, the line UI with numbered prompts. Every method returns null
/// when the user cancels.
abstract class SetupUi {
  Lang get l;
  void say(String text);

  /// A line of text. When [ctrlT] is given, Ctrl+T (or typing it) answers
  /// with that value instead. A [variable] prompt asks for an environment
  /// variable's name: text that looks like a pasted key instead is masked
  /// before it is submitted.
  Future<String?> text(
    String prompt, {
    String fallback = '',
    String? ctrlT,
    bool variable = false,
  });
  Future<String?> pick(
    String title,
    List<Choice> choices, {
    String? initial,
    String hint = '',
    String subtitle = '',
  });

  /// Chooses one of [models], or a typed ID turned into a spec by [custom].
  /// [hidden] are the models the list filters out; a "show all" entry
  /// brings them in.
  Future<String?> pickModel(
    String title,
    List<ModelEntry> models, {
    String? initial,
    required String Function(String id) custom,
    List<ModelEntry> hidden = const [],
  });

  /// Checks any number of [models]. Null or empty means skipped.
  Future<List<String>?> pickMany(
    String title,
    List<ModelEntry> models, {
    String hint = '',
    List<ModelEntry> hidden = const [],
  });
}

/// Numbered prompts on a plain terminal.
class LineSetupUi implements SetupUi {
  final Settings config;
  final Input input;
  LineSetupUi(this.config, this.input);
  Terminal get t => config.host.terminal;
  @override
  Lang get l => config.lang;
  @override
  void say(String text) => t.write('${config.redact(text)}\n');
  @override
  Future<String?> text(
    String prompt, {
    String fallback = '',
    String? ctrlT,
    bool variable = false,
  }) async {
    if (variable) {
      // Echo is off before the prompt is written: a key pasted here (even
      // as soon as the prompt appears) is not shown. The answer is shown
      // back only when it reads as a variable name.
      return withoutEcho(t, (hidden) async {
        t.write(
          config.redact(
            fallback.isEmpty ? '$prompt: ' : '$prompt [$fallback]: ',
          ),
        );
        final line = (await input.next())?.trim();
        if (hidden) {
          final shown = line == null || line.isEmpty
              ? (line == null ? '' : fallback)
              : variableName(line)
              ? line
              : '•' * 8;
          t.write('$shown\n');
        }
        if (line == null) return null;
        return line.isEmpty ? fallback : line;
      }, onInterrupt: input.interrupt);
    }
    t.write(
      config.redact(fallback.isEmpty ? '$prompt: ' : '$prompt [$fallback]: '),
    );
    final line = await input.next();
    if (line == null) return null;
    return line.trim().isEmpty ? fallback : line.trim();
  }

  @override
  Future<String?> pick(
    String title,
    List<Choice> choices, {
    String? initial,
    String hint = '',
    String subtitle = '',
  }) async {
    final numbered = <Choice>[];
    say('$title${hint.isEmpty ? '' : '  ($hint)'}');
    if (subtitle.isNotEmpty) say('  $subtitle');
    for (final c in choices) {
      if (c.heading) {
        say('  ${c.label}');
      } else {
        numbered.add(c);
        say(
          '   ${c.key?.toUpperCase() ?? numbered.length}. ${c.label}${c.detail.isEmpty ? '' : '  ${c.detail}'}',
        );
      }
    }
    final i = numbered.indexWhere((c) => c.value == initial);
    final fallback = '${i < 0 ? 1 : i + 1}';
    while (true) {
      final answer = await text(l('Choose', '选择'), fallback: fallback);
      if (answer == null) return null;
      final n = int.tryParse(answer);
      if (n != null && n >= 1 && n <= numbered.length)
        return numbered[n - 1].value;
      final named = numbered
          .where(
            (c) =>
                c.value == answer ||
                c.label == answer ||
                c.key != null && c.key!.toLowerCase() == answer.toLowerCase(),
          )
          .firstOrNull;
      if (named != null) return named.value;
      say(l('Enter a number from the list.', '请输入列表里的编号。'));
    }
  }

  @override
  Future<String?> pickModel(
    String title,
    List<ModelEntry> models, {
    String? initial,
    required String Function(String id) custom,
    List<ModelEntry> hidden = const [],
  }) async {
    var shown = models.length <= 20 ? models : <ModelEntry>[];
    say(title);
    if (hidden.isNotEmpty)
      say(
        l(
          '  ${hidden.length} more are filtered out (${hiddenReasons(hidden, l)}); type "all" to list them.',
          '  另有 ${hidden.length} 个已筛除（${hiddenReasons(hidden, l)}），输入 all 显示全部。',
        ),
      );
    if (shown.isEmpty)
      say(
        l(
          '  ${models.length} models. Type words to search, or a full model ID.',
          '  共 ${models.length} 个模型。输入关键词搜索，或直接输入完整的模型 ID。',
        ),
      );
    while (true) {
      final width = shown.fold(
        0,
        (w, m) => m.info.id.length > w ? m.info.id.length : w,
      );
      for (final (i, m) in shown.take(20).indexed) {
        say(
          '   ${'${i + 1}.'.padRight(4)}${m.info.id.padRight(width)}  ${windowLabel(m.info.contextWindow).padLeft(5)}  ${priceLabel(m.info)}${m.source == 'manual' ? '  ${l('added by hand', '手动添加')}' : ''}',
        );
      }
      if (shown.length > 20)
        say(
          l(
            '   … ${shown.length - 20} more; type to narrow',
            '   … 还有 ${shown.length - 20} 个，继续输入可缩小范围',
          ),
        );
      final index = shown
          .take(20)
          .toList()
          .indexWhere((m) => m.spec == initial);
      final answer = await text(
        shown.isEmpty
            ? l('Search or model ID', '搜索或模型 ID')
            : l('Number, search or model ID', '编号、搜索词或模型 ID'),
        fallback: index < 0 ? '' : '${index + 1}',
      );
      if (answer == null) return null;
      if (answer.isEmpty) continue;
      if (answer == 'all' && hidden.isNotEmpty) {
        models = [...models, ...hidden];
        shown = models;
        hidden = const [];
        continue;
      }
      final n = int.tryParse(answer);
      if (n != null && n >= 1 && n <= shown.length && n <= 20)
        return shown[n - 1].spec;
      final exact = models.where(
        (m) => m.info.id == answer || m.spec == answer,
      );
      if (exact.isNotEmpty) return exact.first.spec;
      final found = models.where((m) => fuzzy(m.info.id, answer)).toList();
      if (found.length == 1) return found.single.spec;
      if (found.isEmpty) {
        if (RegExp(r'^\S+$').hasMatch(answer)) {
          say(
            l(
              'Not in the list; using $answer as a custom ID.',
              '列表里没有 $answer，按自定义 ID 使用。',
            ),
          );
          return custom(answer);
        }
        say(l('No model matches "$answer".', '没有匹配“$answer”的模型。'));
        continue;
      }
      shown = found;
    }
  }

  @override
  Future<List<String>?> pickMany(
    String title,
    List<ModelEntry> models, {
    String hint = '',
    List<ModelEntry> hidden = const [],
  }) async {
    var shown = models;
    say('$title${hint.isEmpty ? '' : '  ($hint)'}');
    while (true) {
      for (final (i, m) in shown.take(20).indexed) {
        say(
          '   ${'${i + 1}.'.padRight(4)}${m.info.id}  ${windowLabel(m.info.contextWindow)}  ${priceLabel(m.info)}${m.info.hidden == null ? '' : '  ${hiddenReason(m.info, l)}'}',
        );
      }
      if (hidden.isNotEmpty)
        say(
          l(
            '   ${hidden.length} more filtered out (${hiddenReasons(hidden, l)}); type "all" to list them',
            '   另有 ${hidden.length} 个已筛除（${hiddenReasons(hidden, l)}），输入 all 显示全部',
          ),
        );
      if (shown.length > 20)
        say(
          l(
            '   … ${shown.length - 20} more; type to narrow',
            '   … 还有 ${shown.length - 20} 个，继续输入可缩小范围',
          ),
        );
      final answer = await text(
        l(
          'Numbers to add to favorites (e.g. 1 3), a search, or Enter to skip',
          '要加入常用的编号（例如 1 3）、搜索词，或直接回车跳过',
        ),
      );
      if (answer == null || answer.isEmpty) return null;
      if (answer == 'all' && hidden.isNotEmpty) {
        models = [...models, ...hidden];
        shown = models;
        hidden = const [];
        continue;
      }
      final numbers = answer.split(RegExp(r'[\s,]+')).map(int.tryParse);
      if (numbers.every(
        (n) => n != null && n >= 1 && n <= shown.length && n <= 20,
      ))
        return [for (final n in numbers) shown[n! - 1].spec];
      final found = models.where((m) => fuzzy(m.info.id, answer)).toList();
      if (found.isEmpty) {
        say(l('No model matches "$answer".', '没有匹配“$answer”的模型。'));
      } else {
        shown = found;
      }
    }
  }
}

/// Why [m] is filtered out of its list by default.
String hiddenReason(ModelInfo m, Lang l) => switch (m.hidden) {
  'tools' => l('no tool calls', '不支持工具调用'),
  'chat' => l('not a chat model', '非对话模型'),
  _ => '',
};

/// The reasons among [models], e.g. `12 no tool calls, 3 not a chat model`.
String hiddenReasons(List<ModelEntry> models, Lang l) {
  final counts = <String, int>{};
  for (final m in models) {
    final r = hiddenReason(m.info, l);
    counts[r] = (counts[r] ?? 0) + 1;
  }
  return [
    for (final e in counts.entries) '${e.value} ${e.key}',
  ].join(l(', ', '，'));
}

/// First-run setup, `harness init`, `/connect` and the fallbacks when a
/// model list cannot be fetched.
class Setup {
  final Settings config;
  final Catalog catalog;
  final SetupUi ui;

  /// Finds a local model server; replaced in tests.
  final Future<(String, String)?> Function() localProbe;
  Setup(this.config, this.catalog, this.ui, {this.localProbe = probeLocal});
  Lang get l => ui.l;
  Map<String, String> get env => config.host.environment;

  /// Connections added in this flow but not saved yet: a connection whose
  /// key is rejected is not kept.
  final _pending = <String>{};

  void _commit(String name) {
    if (_pending.remove(name)) config.save();
  }

  void _drop(String name) {
    if (_pending.remove(name)) config.connections.remove(name);
  }

  /// Whether no locale says which language to use, so the first screen
  /// offers to switch.
  bool get _languageUnknown {
    final ui0 = config.data['ui'];
    return (ui0 is! Map || ui0['language'] == null) &&
        ![
          'LC_ALL',
          'LC_MESSAGES',
          'LANG',
          'LANGUAGE',
          'HARNESS_LANG',
        ].any((k) => (env[k] ?? '').isNotEmpty);
  }

  /// The connections to start from: ready ones first (built-in services,
  /// and gateways known by their key variable), then built-in ones still
  /// missing a key, then a local server and ways to add another. Returns a
  /// connection name, `scripted` for the demo, or null.
  Future<String?> pickConnection({bool demo = false}) async {
    final local = catalog.connection('local') == null
        ? await localProbe()
        : null;
    // Offered for as long as this screen is open, so it can switch back.
    final offerLanguage = demo && _languageUnknown;
    while (true) {
      final all = catalog.connections.where(
        (c) => c.name != 'openai-responses' || !c.builtin,
      );
      final ready = all.where((c) => c.ready(env)).toList();
      final missing = all.where((c) => !c.ready(env)).toList();
      final gateways = [
        for (final MapEntry(key: variable, value: (name, base))
            in knownGateways.entries)
          if ((env[variable] ?? '').isNotEmpty &&
              catalog.connection(name) == null &&
              providers.containsKey('openai'))
            (name, base, variable),
      ];
      String describe(Connection c) =>
          '${protocolNames[c.protocol]}${c.builtin ? '' : ' · ${safeUrl(c.baseUrl)}'} · ${c.keyless
              ? l('no key needed', '无需密钥')
              : c.ready(env)
              ? '${c.apiKeyEnv} ✓'
              : l('needs ${c.apiKeyEnv}', '需要 ${c.apiKeyEnv}')}';
      final choices = [
        if (ready.isNotEmpty || gateways.isNotEmpty)
          Choice(l('Key found', '检测到密钥'), '', heading: true),
        for (final c in ready) Choice(c.name, c.name, detail: describe(c)),
        for (final (name, base, variable) in gateways)
          Choice(
            name,
            ':gateway $name',
            detail:
                '${safeUrl(base)} · ${protocolNames['openai']} · $variable ✓',
          ),
        if (missing.isNotEmpty)
          Choice(l('No key found', '未检测到密钥'), '', heading: true),
        for (final c in missing) Choice(c.name, c.name, detail: describe(c)),
        Choice(l('Other', '其他'), '', heading: true),
        if (catalog.connection('local') == null)
          Choice(
            l('Local model', '本地模型'),
            ':local',
            detail: local == null
                ? l(
                    'Ollama or LM Studio; nothing answered on :11434 or :1234',
                    'Ollama / LM Studio · 未探测到 :11434 或 :1234',
                  )
                : l(
                    '${local.$1} found at ${local.$2}',
                    '已探测到 ${local.$1} · ${local.$2}',
                  ),
          ),
        Choice(
          l('+ Custom gateway…', '+ 自定义网关…'),
          ':custom',
          detail: l(
            'any OpenAI, Anthropic or Gemini compatible URL',
            '任意 OpenAI / Anthropic / Gemini 兼容地址',
          ),
        ),
        if (demo)
          Choice(
            l('Try the demo first', '先看演示'),
            'scripted',
            detail: l('scripted · calls no API', 'scripted · 不调用 API'),
          ),
        if (offerLanguage)
          Choice(
            l('中文', 'English'),
            ':language',
            key: 'l',
            detail: l('switch the language', '切换语言'),
          ),
      ];
      final picked = await ui.pick(
        l('Choose a connection', '选择连接'),
        choices,
        initial:
            ready.firstOrNull?.name ??
            (gateways.isEmpty ? null : ':gateway ${gateways.first.$1}') ??
            (local == null ? null : ':local') ??
            missing.firstOrNull?.name,
        hint: l(
          'models are fetched from it next · Esc leaves without saving',
          '下一步会自动获取它的模型列表 · Esc 退出（不保存）',
        ),
      );
      switch (picked) {
        case ':language':
          final zh = config.lang == Lang.en;
          config.data['ui'] = {
            ...?(config.data['ui'] as Map?),
            'language': zh ? 'zh' : 'en',
          };
          continue;
        case ':custom':
          return (await addConnection())?.name;
        case ':local':
          return (await addConnection(
            base: local?.$2 ?? 'http://localhost:11434/v1',
            protocol: 'openai',
            name: 'local',
            keyless: true,
          ))?.name;
        case final String g when g.startsWith(':gateway '):
          final (name, base, variable) = gateways.firstWhere(
            (e) => e.$1 == g.substring(9),
          );
          config.connections[name] = <String, dynamic>{
            'protocol': 'openai',
            'baseUrl': base,
            'apiKeyEnv': variable,
          };
          _pending.add(name);
          return name;
      }
      return picked;
    }
  }

  /// Adds a gateway or local endpoint. Only the base URL has to be typed;
  /// the protocol, name and key variable have defaults derived from it.
  /// The connection is saved once its models are fetched, or once it is
  /// clear the key is not the problem; [chooseModel] does that.
  Future<Connection?> addConnection({
    String? base,
    String? protocol,
    String? name,
    bool keyless = false,
    String? variable,
    String? suggestBase,
    String? suggestProtocol,
  }) async {
    while (base == null) {
      final typed = await ui.text(
        l(
          'Base URL (for example https://openrouter.ai/api/v1)',
          'Base URL（例如 https://openrouter.ai/api/v1）',
        ),
        fallback: suggestBase ?? '',
      );
      if (typed == null) return null;
      try {
        base = checkedEndpoint(typed);
      } on FormatException catch (e) {
        ui.say(e.message);
      }
    }
    if (azure(base))
      ui.say(
        l(
          'Azure OpenAI does not list deployments, so they are typed by hand. Azure also expects an api-key header that the OpenAI adapter does not send yet; chat may be refused.',
          'Azure OpenAI 不会列出部署名，需要手动填写。另外 Azure 使用 api-key 请求头，当前的 OpenAI 适配器还不支持，对话可能被拒绝。',
        ),
      );
    protocol ??= await ui.pick(l('Protocol', '协议'), [
      for (final p in protocolNames.entries)
        Choice(
          p.value,
          p.key,
          detail: p.key == guessProtocol(base)
              ? l('guessed from the URL', '根据地址推断')
              : '',
        ),
    ], initial: suggestProtocol ?? guessProtocol(base));
    if (protocol == null) return null;
    final names = catalog.connections.map((c) => c.name).toSet();
    while (name == null || config.connections.containsKey(name)) {
      final typed = await ui.text(
        l('Connection name', '连接名称'),
        fallback: suggestName(base, names),
      );
      if (typed == null) return null;
      try {
        name = checkedName(typed);
        if (config.connections.containsKey(name)) {
          ui.say(l('A connection named $name exists.', '已经有名为 $name 的连接。'));
          name = null;
        }
      } on FormatException catch (e) {
        ui.say(e.message);
      }
    }
    if (!keyless) {
      variable = await askVariable(
        name,
        local: loopback(base),
        fallback: variable,
      );
      if (variable == null) return null;
      if (variable == ':none') variable = null;
    }
    config.connections[name] = <String, dynamic>{
      'protocol': protocol,
      'baseUrl': base,
      'apiKeyEnv': ?variable,
      if (azure(base)) 'discovery': 'off',
    };
    _pending.add(name);
    return catalog.connection(name);
  }

  /// The name of the variable holding [name]'s key, guessed from the name
  /// and shown with the key variables set here. `:none` for a local server
  /// without a key; null when cancelled.
  Future<String?> askVariable(
    String name, {
    bool local = false,
    String? fallback,
  }) async {
    final found = [
      for (final k in env.keys)
        if (RegExp(r'_(API_KEY|KEY|TOKEN)$').hasMatch(k) && env[k]!.isNotEmpty)
          k,
    ]..sort();
    if (found.isNotEmpty && !local)
      ui.say(
        l(
          'Key variables set here: ${found.join(', ')}',
          '当前环境里的密钥变量：${found.join('、')}',
        ),
      );
    while (true) {
      final typed = await ui.text(
        local
            ? l('API key variable (empty for none)', 'API key 环境变量名（本地服务可留空）')
            : l(
                'API key environment variable (the name, not the key)',
                'API key 所在的环境变量名（不是 key 本身）',
              ),
        fallback: fallback ?? (local ? '' : suggestKeyVariable(name)),
        variable: true,
      );
      if (typed == null) return null;
      if (typed.isEmpty && local) return ':none';
      if (goodVariable(typed) && !env.values.contains(typed)) {
        if ((env[typed] ?? '').isEmpty)
          ui.say(
            l(
              '$typed is not set in this shell. The connection is saved; export it and restart harness to fetch models.',
              '当前 shell 里没有设置 $typed。连接会先保存，export 之后重启 harness 即可获取模型。',
            ),
          );
        return typed;
      }
      ui.say(variableHint);
    }
  }

  /// Changes a configured connection's address, protocol or key variable.
  Future<void> editConnection(String name) async {
    while (true) {
      final c = catalog.connection(name);
      final stored = config.connections[name];
      if (c == null || stored is! Map) return;
      final field = await ui.pick(l('Connection $name', '连接 $name'), [
        Choice('Base URL', 'baseUrl', detail: safeUrl(c.baseUrl)),
        Choice(
          l('Protocol', '协议'),
          'protocol',
          detail: '${protocolNames[c.protocol]}',
        ),
        Choice(
          l('Key variable', '密钥变量'),
          'apiKeyEnv',
          detail: c.apiKeyEnv ?? l('none', '无'),
        ),
        Choice(l('Done', '完成'), 'done'),
      ]);
      if (field == null || field == 'done') return;
      switch (field) {
        case 'baseUrl':
          final typed = await ui.text('Base URL', fallback: c.baseUrl);
          if (typed == null) continue;
          try {
            stored['baseUrl'] = checkedEndpoint(typed);
          } on FormatException catch (e) {
            ui.say(e.message);
            continue;
          }
        case 'protocol':
          final p = await ui.pick(l('Protocol', '协议'), [
            for (final p in protocolNames.entries) Choice(p.value, p.key),
          ], initial: c.protocol);
          if (p == null) continue;
          stored['protocol'] = p;
        case 'apiKeyEnv':
          final v = await askVariable(
            name,
            local: loopback(c.baseUrl),
            fallback: c.apiKeyEnv,
          );
          if (v == null) continue;
          if (v == ':none') {
            stored.remove('apiKeyEnv');
          } else {
            stored['apiKeyEnv'] = v;
          }
      }
      config.validateConnection(stored, name);
      config.save();
      ui.say(l('Saved connection $name.', '已保存连接 $name。'));
    }
  }

  String? recommended(Connection c, List<ModelEntry> models) {
    final specs = models.map((m) => m.spec).toSet();
    for (final s in [
      config.defaultModel,
      ...config.favorites,
      if (c.builtin) '${c.name}/${providers[c.protocol]!.$3}',
    ]) {
      if (specs.contains(s)) return s;
    }
    return models.firstOrNull?.spec;
  }

  /// Fetches [name]'s models and lets the user choose one.
  Future<String?> chooseModel(String name) async =>
      (await _choose(name, many: false))?.firstOrNull;

  /// After adding a connection: fetches its models and lets the user check
  /// the ones to keep in the favorites. Empty when skipped.
  Future<List<String>?> chooseModels(String name) => _choose(name, many: true);

  /// Fetches [name]'s models, then offers them. When there is no list,
  /// explains why and falls back to typing IDs.
  Future<List<String>?> _choose(String name, {required bool many}) async {
    var c = catalog.connection(name)!;
    Future<List<String>?> offer(List<ModelEntry> list) async {
      final title = l('Choose a model · ${c.name}', '选择模型 · ${c.name}');
      // The full upstream list is kept; models it filters out come in
      // through "show all".
      final hidden = [
        for (final m in catalog.models(c, all: true))
          if (m.info.hidden != null) m,
      ];
      if (many) {
        return await ui.pickMany(
              l('Add models from ${c.name} to favorites', '从 ${c.name} 加入常用'),
              list,
              hidden: hidden,
            ) ??
            const [];
      }
      final spec = await ui.pickModel(
        title,
        list,
        initial: recommended(c, list),
        custom: (id) => '${c.name}/$id',
        hidden: hidden,
      );
      return spec == null ? null : [spec];
    }

    Future<List<String>?> typed() async {
      final ids = await manual(c);
      if (ids == null) return null;
      if (ids == ':protocol') {
        final p = await ui.pick(l('Protocol', '协议'), [
          for (final p in protocolNames.entries)
            if (p.key != c.protocol) Choice(p.value, p.key),
        ]);
        if (p == null) return null;
        config.connections[c.name] = <String, dynamic>{
          ...?config.connections[c.name] as Json?,
          'protocol': p,
        }..remove('discovery');
        return _choose(c.name, many: many);
      }
      return [ids];
    }

    while (true) {
      if (!c.ready(env)) {
        _commit(c.name);
        final spec = await missingKey(c);
        return spec == null ? null : [spec];
      }
      ui.say(
        c.discovery
            ? l('Fetching models from ${c.name}…', '正在从 ${c.name} 获取模型列表…')
            : l('${c.name} has no model list.', '${c.name} 不提供模型列表。'),
      );
      final d = await catalog.refresh(c);
      c = catalog.connection(c.name)!;
      List<ModelEntry> models() => catalog.models(c);
      void trace() {
        for (final a in d.attempts) ui.say('  $a');
      }

      if (d.status != 'auth') _commit(c.name);
      switch (d.status) {
        case 'ok':
          ui.say(
            l(
              '✓ ${c.name}: ${d.models.length} models${d.hidden == 0 ? '' : ' (${d.hidden} without chat or tool support hidden)'}',
              '✓ ${c.name}：获取到 ${d.models.length} 个模型${d.hidden == 0 ? '' : '（已隐藏 ${d.hidden} 个不支持对话或工具调用的）'}',
            ),
          );
          return offer(models());
        case 'manual':
          final list = models();
          if (list.isEmpty) return typed();
          return offer(list);
        case 'empty':
          ui.say(
            l(
              '${c.name} listed no chat models${d.hidden == 0 ? '' : ' (${d.hidden} hidden: no chat or tool support)'}.${c.kind == 'local' ? ' Pull one first, for example: ollama pull qwen3:14b' : ''}',
              '${c.name} 没有列出可对话的模型${d.hidden == 0 ? '' : '（${d.hidden} 个因不支持对话或工具调用被隐藏）'}。${c.kind == 'local' ? '先拉取一个，例如：ollama pull qwen3:14b' : ''}',
            ),
          );
          return typed();
        case 'unsupported':
          ui.say(
            l(
              '● ${c.name} does not offer a model list',
              '● ${c.name} 没有提供模型列表',
            ),
          );
          trace();
          ui.say(
            l(
              'The connection itself may be fine: many gateways only expose chat. Add model IDs by hand.',
              '连接本身可能没有问题，很多网关只开放对话接口。请手动填写模型 ID。',
            ),
          );
          if (config.connections.containsKey(c.name)) {
            config.connections[c.name]['discovery'] = 'off';
            config.save();
          }
          return typed();
        case 'forbidden':
          ui.say(
            l(
              '● ${c.name} refused to list models (403)',
              '● ${c.name} 拒绝列出模型（403）',
            ),
          );
          trace();
          final next = await ui.pick(
            l(
              'The key may lack permission to list models while chat still works, or it may be the wrong key.',
              '可能是这个密钥没有列模型的权限（对话仍可用），也可能是密钥不对。',
            ),
            [
              Choice(l('Add model IDs by hand', '手动填写模型 ID'), 'manual'),
              if (!c.keyless)
                Choice(l('Use another key variable', '换一个密钥变量'), 'key'),
            ],
          );
          if (next == 'manual') return typed();
          if (next != 'key' || !await changeKey(c)) return null;
          c = catalog.connection(c.name)!;
        case 'auth':
          final tail = keyTail(c.key(env));
          ui.say(
            l(
              '✗ ${c.name} rejected the key · ${d.attempts.lastOrNull?.split(' → ').last ?? '401'}\n  Key from ${c.apiKeyEnv}${tail.isEmpty ? '' : ' (ends $tail)'}. Common causes: an expired key, a key for another service, or a gateway that expects a different variable.',
              '✗ ${c.name} 拒绝了密钥 · ${d.attempts.lastOrNull?.split(' → ').last ?? '401'}\n  使用的是环境变量 ${c.apiKeyEnv}${tail.isEmpty ? '' : '（末 4 位 $tail）'}。常见原因：密钥过期、用了别家服务的密钥、网关需要另一个变量。',
            ),
          );
          final variables = [
            for (final k in env.keys)
              if (RegExp(r'_(API_KEY|KEY|TOKEN)$').hasMatch(k) &&
                  env[k]!.isNotEmpty)
                k,
          ]..sort();
          final next = await ui.pick(l('What next?', '接下来？'), [
            Choice(
              l('Use another variable', '换一个变量'),
              'key',
              detail: variables.isEmpty
                  ? ''
                  : l(
                      'set here: ${variables.join(', ')}',
                      '当前环境里有：${variables.join('、')}',
                    ),
            ),
            if (_pending.contains(c.name))
              Choice(l('Change the address or protocol', '返回修改地址或协议'), 'form'),
          ]);
          if (next == 'form') {
            final old = Json.from(config.connections[c.name]);
            _drop(c.name);
            final again = await addConnection(
              name: c.name,
              variable: old['apiKeyEnv'],
              suggestBase: old['baseUrl'],
              suggestProtocol: old['protocol'],
            );
            if (again == null) return null;
            c = again;
            continue;
          }
          if (next != 'key' || !await changeKey(c)) {
            _drop(c.name);
            return null;
          }
          c = catalog.connection(c.name)!;
        case 'nokey':
          final spec = await missingKey(c);
          return spec == null ? null : [spec];
        default:
          // offline or unavailable
          ui.say(
            d.status == 'offline'
                ? c.kind == 'local'
                      ? l(
                          '● Could not reach ${safeUrl(c.baseUrl)}. Is the local server running?',
                          '● 连不上 ${safeUrl(c.baseUrl)}，本地服务是否已启动？',
                        )
                      : l('● Could not reach ${c.name}', '● 连不上 ${c.name}')
                : l(
                    '● ${c.name} is busy or failing (rate limit or server error)',
                    '● ${c.name} 暂时不可用（限流或服务端错误）',
                  ),
          );
          trace();
          final cached = models();
          if (catalog.hasList(c) && cached.isNotEmpty) {
            ui.say(l('Using the list fetched earlier.', '先使用之前获取的模型列表。'));
            return offer(cached);
          }
          final next = await ui.pick(l('What next?', '接下来？'), [
            Choice(l('Retry', '重试'), 'retry'),
            Choice(l('Add model IDs by hand', '手动填写模型 ID'), 'manual'),
          ]);
          if (next == 'manual') return typed();
          if (next != 'retry') return null;
      }
    }
  }

  Future<bool> changeKey(Connection c) async {
    final typed = await askVariable(c.name, fallback: c.apiKeyEnv);
    if (typed == null || typed == ':none' || typed == c.apiKeyEnv) return false;
    config.connections[c.name] = <String, dynamic>{
      ...?config.connections[c.name] as Json?,
      'protocol': c.protocol,
      'baseUrl': c.baseUrl,
      'apiKeyEnv': typed,
    };
    if (!_pending.contains(c.name)) config.save();
    return true;
  }

  /// No key in the environment: say how to provide one, or take another
  /// variable name. The model can still be chosen by ID so the next start
  /// works once the key is exported.
  Future<String?> missingKey(Connection c) async {
    ui.say(
      l(
        '${c.apiKeyEnv} is not set in this shell. harness reads keys from environment variables and stores only their names. Add export ${c.apiKeyEnv}=… to your shell profile and restart harness, or name another variable that is set.',
        '当前 shell 里还读不到 ${c.apiKeyEnv}。harness 只从环境变量读密钥，配置里只保存变量名。请在 shell 配置里加上 export ${c.apiKeyEnv}=…，然后重新运行 harness；也可以填写另一个已经设置的变量名。',
      ),
    );
    final typed = await ui.text(
      l('API key environment variable', 'API key 所在的环境变量名'),
      fallback: c.apiKeyEnv ?? '',
      variable: true,
    );
    if (typed == null) return null;
    if (typed != c.apiKeyEnv) {
      if (!goodVariable(typed) || env.values.contains(typed)) {
        ui.say(variableHint);
        return null;
      }
      config.connections[c.name] = <String, dynamic>{
        ...?config.connections[c.name] as Json?,
        'protocol': c.protocol,
        'baseUrl': c.baseUrl,
        'apiKeyEnv': typed,
      };
      config.save();
      if ((env[typed] ?? '').isNotEmpty) return chooseModel(c.name);
    }
    final id = await ui.text(
      l('Model ID', '模型 ID'),
      fallback: c.builtin ? providers[c.protocol]!.$3 : '',
    );
    if (id == null || !RegExp(r'^\S+$').hasMatch(id)) return null;
    return '${c.name}/$id';
  }

  /// Model IDs typed by hand. Checking them costs a request each, so it
  /// happens only when the user chooses it. Returns the first spec kept,
  /// `:protocol` when the user asks to try another protocol, or null.
  Future<String?> manual(Connection c) async {
    final configured = config.connections.containsKey(c.name);
    final typed = await ui.text(
      configured
          ? l(
              'Model IDs (separate several with commas or spaces; Ctrl+T or :protocol tries another protocol)',
              '模型 ID（可以一次输入多个，用逗号或空格分隔；Ctrl+T 或输入 :protocol 改协议再试）',
            )
          : l(
              'Model IDs (separate several with commas or spaces)',
              '模型 ID（可以一次输入多个，用逗号或空格分隔）',
            ),
      ctrlT: configured ? ':protocol' : null,
    );
    if (typed == null) return null;
    if (typed == ':protocol' && configured) return ':protocol';
    final ids = typed
        .split(RegExp(r'[,\s]+'))
        .where((s) => s.isNotEmpty)
        .toSet()
        .toList();
    if (ids.isEmpty) return null;
    final kept = await verify(c, ids);
    if (kept.isEmpty) return null;
    final stored = config.connections[c.name];
    if (stored is Map) {
      stored['models'] = {
        ...?(stored['models'] as List?)?.cast<String>(),
        ...kept,
      }.toList();
    }
    for (final id in kept.skip(1)) {
      config.favor('${c.name}/$id');
    }
    config.save();
    return '${c.name}/${kept.first}';
  }

  /// Offers one short request per model to catch typos. Skipping is the
  /// default because each check is a billed call.
  Future<List<String>> verify(Connection c, List<String> ids) async {
    final choice = await ui.pick(
      l(
        'Check ${ids.length == 1 ? 'this model' : 'these ${ids.length} models'}?',
        '验证${ids.length == 1 ? '这个模型' : '这 ${ids.length} 个模型'}吗？',
      ),
      [
        Choice(
          l('Skip', '跳过'),
          'skip',
          detail: l(
            'mark as unchecked; the first message shows whether it works',
            '标记为未验证，第一次对话时就知道是否可用',
          ),
        ),
        Choice(
          l('Check', '验证'),
          'check',
          detail: l(
            'sends one real request per model, up to 16 output tokens; billed by the provider',
            '每个模型发一条真实请求，最多输出 16 个 token，会按服务商计费',
          ),
        ),
      ],
      initial: 'skip',
    );
    if (choice != 'check') return ids;
    final kept = <String>[];
    for (var id in ids) {
      while (true) {
        var problem = await probe('${c.name}/$id');
        if (problem != null &&
            problem.contains('HTTP 400') &&
            await probe('${c.name}/$id', tools: false) == null) {
          problem = l(
            'answers, but refused the tool definition; the agent needs tool calls',
            '能回应，但拒绝了工具定义；Agent 需要工具调用',
          );
        }
        if (problem != null && c.stream && !problem.contains('HTTP')) {
          // Some gateways fail only when streaming: try once without it,
          // and turn streaming off for the connection if that works.
          if (await probe('${c.name}/$id', stream: false) == null) {
            final stored = config.connections[c.name];
            if (stored is Map) stored['stream'] = false;
            ui.say(
              l(
                '  Streaming failed on ${c.name}; turned it off for this connection.',
                '  ${c.name} 的流式请求失败，已为这个连接关闭流式。',
              ),
            );
            problem = null;
          }
        }
        catalog.cache.check(
          catalog.connection(c.name) ?? c,
          id,
          ok: problem == null,
          at: catalog.now(),
        );
        if (problem == null) {
          ui.say(
            l(
              '  ✓ $id  ${catalog.connection(c.name)!.stream ? 'streaming' : 'no streaming'} ✓ · tool calls ✓',
              '  ✓ $id  ${catalog.connection(c.name)!.stream ? '流式' : '非流式'} ✓ · 工具调用 ✓',
            ),
          );
          kept.add(id);
          break;
        }
        ui.say('  ✗ $id  $problem');
        final next = await ui.pick(l('$id did not answer', '$id 没有正常回应'), [
          Choice(l('Edit the ID', '修改 ID'), 'edit'),
          Choice(l('Remove it', '移除'), 'remove'),
          Choice(l('Keep it anyway (unchecked)', '仍然保留（标记“未验证”）'), 'keep'),
        ]);
        if (next == 'edit') {
          final fixed = await ui.text(l('Model ID', '模型 ID'), fallback: id);
          if (fixed != null && RegExp(r'^\S+$').hasMatch(fixed)) {
            id = fixed;
            continue;
          }
          break;
        }
        if (next == 'keep') kept.add(id);
        break;
      }
    }
    return kept;
  }

  /// Sends one minimal request to [spec]. Returns null when it answered,
  /// else why it did not.
  /// The request carries one tool definition, so an endpoint that refuses
  /// tool calling fails the check too; [tools] false leaves it out.
  Future<String?> probe(String spec, {bool? stream, bool tools = true}) async {
    final profile = catalog.resolve(spec)..['maxOutputTokens'] = 16;
    if (stream != null) profile['stream'] = stream;
    try {
      final client = config.host.clients.build(profile, env);
      await client
          .stream(
            [
              {'role': 'user', 'text': 'Reply with OK.'},
            ],
            {
              if (tools)
                'noop': {
                  'type': 'object',
                  'properties': <String, dynamic>{},
                  'description': 'Does nothing. Do not call it.',
                },
            },
            Cancellation(),
          )
          .drain<void>()
          .timeout(const Duration(seconds: 30));
      return null;
    } on ModelError catch (e) {
      return '${e.kind}${e.httpStatus == null ? '' : ' (HTTP ${e.httpStatus})'}';
    } on TimeoutException {
      return 'timeout';
    } on FormatException catch (e) {
      return config.redact(e.message);
    }
  }

  /// Saves [spec] as a favorite, and as the default when there is none yet
  /// or [makeDefault] says so.
  void remember(String spec, {bool makeDefault = false}) {
    config.favor(spec);
    if (makeDefault || config.defaultModel == null)
      config.data['defaultModel'] = spec;
    config.save();
  }

  /// The interactive path of `harness init` and the first start: choose a
  /// connection, then a model from its list. Esc on the model list goes
  /// back to the connections.
  Future<String?> run({bool firstRun = false}) async {
    String? spec;
    while (spec == null) {
      final name = await pickConnection(demo: firstRun);
      if (name == null) {
        for (final n in [..._pending]) {
          _drop(n);
        }
        return null;
      }
      if (name == 'scripted') return name;
      spec = await chooseModel(name);
      _drop(name);
    }
    var makeDefault = config.defaultModel == null;
    if (!makeDefault && config.defaultModel != spec) {
      makeDefault =
          await ui.pick(l('Make $spec the default model?', '把 $spec 设为默认模型？'), [
            Choice(l('Yes', '是'), 'yes'),
            Choice(l('No, use it only when chosen', '否，只在选择时使用'), 'no'),
          ]) ==
          'yes';
    }
    remember(spec, makeDefault: makeDefault);
    ui.say(
      makeDefault
          ? l('✓ Default model: $spec', '✓ 已设为默认模型：$spec')
          : l('✓ Added $spec to favorites', '✓ 已把 $spec 加入常用'),
    );
    if (config.backup != null)
      ui.say(
        l(
          'Upgraded the configuration; the previous file is at ${config.backup}.',
          '配置已升级为新格式，原文件备份在 ${config.backup}。',
        ),
      );
    final variable = catalog.split(spec)?.$1.apiKeyEnv;
    ui.say(
      l(
        'Saved to ${config.file.path}${variable == null ? '' : ' · only the variable name $variable is stored'}. Switch models any time with /model.',
        '配置写入 ${config.file.path}${variable == null ? '' : ' · 只保存变量名 $variable'}。随时用 /model 切换模型。',
      ),
    );
    return spec;
  }
}

/// `harness init`. With `--provider` (or without a terminal) it runs from
/// flags alone, as scripts expect; otherwise it walks through choosing a
/// connection and a model.
///
/// [setupFlags] replaces the command's flags; the first-run prompt passes
/// none so options meant for the session (`--tier yolo`) are not saved.
Future<String?> initialize(
  Settings config,
  Input input, {
  Map<String, String>? setupFlags,
  bool firstRun = false,
}) async {
  final flags = setupFlags ?? config.flags,
      t = config.host.terminal,
      env = config.host.environment;
  final quiet =
      flags.containsKey('--non-interactive') ||
      (!t.inputIsTerminal && flags.containsKey('--provider'));
  final ui = LineSetupUi(config, input);
  var l = config.lang;
  final ui0 = config.data['ui'];
  final locale = [
    'LC_ALL',
    'LC_MESSAGES',
    'LANG',
    'LANGUAGE',
    'HARNESS_LANG',
  ].any((k) => (env[k] ?? '').isNotEmpty);
  if (!quiet && !locale && (ui0 is! Map || ui0['language'] == null)) {
    final answer = (await ui.text(
      'Language / 界面语言 (en, zh)',
      fallback: 'en',
    ))?.toLowerCase();
    if (answer == null)
      throw const FormatException('Setup cancelled; nothing changed.');
    final zh = answer.startsWith('zh') || answer == '中文' || answer == 'cn';
    if (!zh && !answer.startsWith('en'))
      throw const FormatException('Expected en or zh.');
    config.data['ui'] = {...?(ui0 as Map?), 'language': zh ? 'zh' : 'en'};
    l = zh ? Lang.chinese : Lang.en;
  }
  final catalog = Catalog(config);
  final setup = Setup(config, catalog, ui);
  if (!flags.containsKey('--provider') && !flags.containsKey('--protocol')) {
    if (quiet)
      throw const FormatException('Pass --provider with --non-interactive.');
    final spec = await setup.run(firstRun: firstRun);
    if (spec == null) {
      throw const FormatException('Setup cancelled; nothing changed.');
    }
    return spec;
  }

  // Scripted setup from flags.
  final provider = flags['--provider'] ?? flags['--protocol']!;
  final existing = config.connections.containsKey(provider)
      ? catalog.connection(provider)
      : null;
  if (existing == null && !providers.containsKey(provider))
    throw FormatException(
      'Unknown provider $provider. Use one of ${providers.keys.join(', ')}.',
    );
  final def = existing == null ? defaults(provider, env) : null;
  final variable = flags['--api-key-env'] ?? flags['--key-env'];
  if (variable != null &&
      (!goodVariable(variable) || env.values.contains(variable)))
    throw const FormatException(variableHint);
  final base = flags['--base-url'] == null
      ? null
      : checkedEndpoint(flags['--base-url']!);
  var connection = existing?.name ?? provider;
  if (existing == null &&
      (base != null && base != def!['baseUrl'] ||
          variable != null && variable != def!['apiKeyEnv'])) {
    final url = base ?? def['baseUrl'] as String;
    final key = variable ?? def['apiKeyEnv'] as String;
    final same = config.connections.entries.where(
      (e) =>
          e.value['protocol'] == provider &&
          e.value['baseUrl'] == url &&
          e.value['apiKeyEnv'] == key,
    );
    connection =
        same.firstOrNull?.key ??
        suggestName(url, catalog.connections.map((c) => c.name));
    config.connections[connection] = <String, dynamic>{
      'protocol': provider,
      'baseUrl': url,
      'apiKeyEnv': key,
    };
  }
  final model =
      flags['--model'] ?? existing?.models.firstOrNull ?? def?['model'];
  if (model == null || !RegExp(r'^\S+$').hasMatch(model))
    throw const FormatException('Pass --model.');
  final spec = '$connection/$model';
  final overrides = <String, dynamic>{
    if (flags['--tier'] != null) 'tier': parseTier(flags['--tier']!),
    if (flags['--stream'] != null)
      'stream': switch (flags['--stream']!.toLowerCase()) {
        'on' || 'y' || 'yes' => true,
        'off' || 'n' || 'no' => false,
        _ => throw const FormatException('Expected stream on or off.'),
      },
  };
  var chosen = spec;
  final name = flags['--name'];
  if (name != null) {
    checkedName(name);
    if (config.aliases.containsKey(name) && !flags.containsKey('--force'))
      throw FormatException(
        'Alias "$name" exists; pass --force to replace it.',
      );
    config.aliases[name] = <String, dynamic>{'model': spec, ...overrides};
    chosen = name;
  } else if (overrides.isNotEmpty) {
    config.modelSettings[spec] = {
      ...?config.modelSettings[spec] as Json?,
      ...overrides,
    };
  }
  config.validateOverrides(
    config.aliases[name] ?? overrides,
    'init',
    extra: const ['model'],
  );
  final makeDefault =
      flags.containsKey('--default') ||
      !flags.containsKey('--no-default') && config.defaultModel == null;
  config.favor(chosen);
  if (makeDefault) config.data['defaultModel'] = chosen;
  config.save();
  final variableName = catalog.connection(connection)!.apiKeyEnv;
  t.write(l('Saved $chosen ($spec).\n', '已保存 $chosen（$spec）。\n'));
  if (variableName != null && (env[variableName] ?? '').isEmpty)
    t.write(
      l(
        'Set $variableName in your shell before running harness, for example: export $variableName=...\n',
        '运行 harness 前请先在 shell 里设置 $variableName，例如：export $variableName=...\n',
      ),
    );
  return chosen;
}
