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
  /// with that value instead. A [secret] prompt masks the entire entry.
  Future<String?> text(
    String prompt, {
    String fallback = '',
    String? ctrlT,
    bool secret = false,
  });

  /// [arrowKeys] enables arrow navigation and Esc in the plain terminal.
  Future<String?> pick(
    String title,
    List<Choice> choices, {
    String? initial,
    String hint = '',
    String subtitle = '',
    bool arrowKeys = false,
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

  /// Runs a whole setup flow, so a real terminal stays in this program's
  /// hands between its prompts.
  Future<T> session<T>(Future<T> Function() body);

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
    bool secret = false,
  }) =>
      // On a real terminal the prompt is written in raw mode, and this
      // program echoes what is typed: a secret prompt shows dots,
      // so a key pasted there (or pasted ahead, with an earlier answer)
      // is never shown.
      input.session(() async {
        t.write(
          config.redact(
            fallback.isEmpty ? '$prompt: ' : '$prompt [$fallback]: ',
          ),
        );
        final line = await input.read(mask: secret);
        if (line == null) return null;
        return line.trim().isEmpty ? fallback : line.trim();
      });

  @override
  Future<T> session<T>(Future<T> Function() body) => input.session(body);

  @override
  Future<String?> pick(
    String title,
    List<Choice> choices, {
    String? initial,
    String hint = '',
    String subtitle = '',
    bool arrowKeys = false,
  }) async {
    final numbered = <Choice>[];
    final arrowHint = l(
      '↑↓ or number · Enter select · Esc cancel',
      '↑↓ 或编号 · Enter 选择 · Esc 取消',
    );
    final help = hint.isEmpty && arrowKeys ? arrowHint : hint;
    say('$title${help.isEmpty ? '' : '  ($help)'}');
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
    if (arrowKeys && numbered.isEmpty) return null;
    var selected = numbered.indexWhere((c) => c.value == initial);
    if (selected < 0) selected = 0;
    final choose = l('Choose', '选择');
    String choiceKey() =>
        numbered[selected].key?.toUpperCase() ?? '${selected + 1}';
    String prompt() => '$choose [${choiceKey()}]: ';
    while (true) {
      final answer = arrowKeys
          ? await input.session(() async {
              t.write(prompt());
              final line = (await input.read(
                onMove: (step) {
                  selected = (selected + step).clamp(0, numbered.length - 1);
                  t.write('\r\x1b[2K${prompt()}');
                },
              ))?.trim();
              return line == '' ? choiceKey() : line;
            })
          : await text(choose, fallback: '${selected + 1}');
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

  // Keep the original configuration until setup succeeds or is cancelled.
  final _pending = <String, Json?>{};

  void _stage(String name, Json next) {
    _pending.putIfAbsent(name, () => config.connections[name] as Json?);
    config.connections[name] = next;
    config.pendingConnections.add(name);
  }

  void _commit(String name) {
    config.save();
    _pending.remove(name);
    config.pendingConnections.remove(name);
  }

  void _drop(String name) {
    if (!_pending.containsKey(name)) return;
    final original = _pending.remove(name);
    config.pendingConnections.remove(name);
    if (original == null) {
      config.connections.remove(name);
    } else {
      config.connections[name] = original;
    }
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

  /// Choose a configured connection, a provider, or a custom endpoint.
  Future<String?> pickConnection({bool demo = false}) async {
    final local = catalog.connection('local') == null
        ? await localProbe()
        : null;
    // Offered for as long as this screen is open, so it can switch back.
    final offerLanguage = demo && _languageUnknown;
    while (true) {
      final configured = catalog.visible();
      final choices = [
        if (configured.isNotEmpty)
          Choice(l('Saved connections', '已保存的连接'), '', heading: true),
        for (final c in configured)
          Choice(
            c.name,
            c.name,
            detail: '${protocolNames[c.protocol]} · ${safeUrl(c.baseUrl)}',
          ),
        Choice(l('Providers', '服务商'), '', heading: true),
        for (final c in catalog.connections.where((c) => c.builtin))
          Choice(c.name, c.name, detail: safeUrl(c.baseUrl)),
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
            configured.firstOrNull?.name ?? (local == null ? null : ':local'),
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
      }
      return picked;
    }
  }

  /// Adds a gateway or local endpoint, prompting for its key before any
  /// network request. The connection is written only after setup succeeds.
  Future<Connection?> addConnection({
    String? base,
    String? protocol,
    String? name,
    bool keyless = false,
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
    while (name == null || names.contains(name)) {
      final typed = await ui.text(
        l('Connection name', '连接名称'),
        fallback: suggestName(base, names),
      );
      if (typed == null) return null;
      try {
        name = checkedName(typed);
        if (names.contains(name)) {
          ui.say(l('A connection named $name exists.', '已经有名为 $name 的连接。'));
          name = null;
        }
      } on FormatException catch (e) {
        ui.say(e.message);
      }
    }
    final key = keyless ? '' : await askKey(name, base, allowNone: true);
    if (key == null) return null;
    final connection = <String, dynamic>{
      'protocol': protocol,
      'baseUrl': base,
      if (azure(base)) 'discovery': 'off',
    };
    config.setKey(connection, key);
    _stage(name, connection);
    return catalog.connection(name);
  }

  Future<String?> askKey(
    String name,
    String base, {
    bool allowNone = false,
  }) async {
    while (true) {
      final key = await ui.text(
        allowNone
            ? l(
                'API key for $name at ${safeUrl(base)} (hidden; Enter for no authentication)',
                '$name 的 API 密钥 · ${safeUrl(base)}（隐藏输入；无需鉴权则直接回车）',
              )
            : l(
                'API key for $name at ${safeUrl(base)} (hidden)',
                '$name 的 API 密钥 · ${safeUrl(base)}（隐藏输入）',
              ),
        secret: true,
      );
      if (key == null || (allowNone && key.isEmpty)) return key;
      if (validApiKey(key)) return key;
      ui.say(
        l('Enter a non-empty API key without spaces.', '请输入非空且不含空格的 API 密钥。'),
      );
    }
  }

  Future<bool> _stageKey(Connection c) async {
    final key = await askKey(c.name, c.baseUrl);
    if (key == null) return false;
    final next = c.toConfig();
    config.setKey(next, key);
    _stage(c.name, next);
    return true;
  }

  /// Replace the key by name without changing the endpoint or model.
  Future<bool> replaceKey(Connection c) async {
    if (!await _stageKey(c)) return false;
    try {
      while (true) {
        final current = catalog.connection(c.name)!;
        final result = await catalog.refresh(current, saveEndpoint: false);
        if (result.status != 'auth') {
          _commit(c.name);
          ui.say(l('Saved API key for ${c.name}.', '已保存 ${c.name} 的 API 密钥。'));
          return true;
        }
        _rejected(current);
        if (!await _stageKey(current)) return false;
      }
    } finally {
      _drop(c.name);
    }
  }

  /// Changes a connection's address, protocol or key.
  Future<void> editConnection(String name) async {
    while (true) {
      final c = catalog.connection(name);
      if (c == null) return;
      final field = await ui.pick(l('Connection $name', '连接 $name'), [
        Choice('Base URL', 'baseUrl', detail: safeUrl(c.baseUrl)),
        Choice(
          l('Protocol', '协议'),
          'protocol',
          detail: '${protocolNames[c.protocol]}',
        ),
        Choice(l('Replace API key', '更换 API 密钥'), 'key'),
        Choice(l('Done', '完成'), 'done'),
      ]);
      if (field == null || field == 'done') return;
      if (field == 'key') {
        await replaceKey(c);
        continue;
      }
      final next = c.toConfig();
      if (field == 'baseUrl') {
        final typed = await ui.text('Base URL', fallback: c.baseUrl);
        if (typed == null) continue;
        try {
          next['baseUrl'] = checkedEndpoint(typed);
        } on FormatException catch (e) {
          ui.say(e.message);
          continue;
        }
      } else {
        final p = await ui.pick(l('Protocol', '协议'), [
          for (final p in protocolNames.entries) Choice(p.value, p.key),
        ], initial: c.protocol);
        if (p == null) continue;
        next['protocol'] = p;
      }
      if (next['baseUrl'] == c.baseUrl && next['protocol'] == c.protocol)
        continue;
      final key = await askKey(name, next['baseUrl'], allowNone: true);
      if (key == null) continue;
      config.setKey(next, key);
      config.validateConnection(next, name);
      _stage(name, next);
      try {
        _commit(name);
      } finally {
        _drop(name);
      }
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
      (await _chooseAndSave(name, many: false))?.firstOrNull;

  /// After adding a connection: fetch models and choose favorites.
  Future<List<String>?> chooseModels(String name) =>
      _chooseAndSave(name, many: true);

  Future<List<String>?> _chooseAndSave(
    String name, {
    required bool many,
  }) async {
    try {
      final chosen = await _choose(name, many: many);
      if (chosen != null && _pending.containsKey(name)) _commit(name);
      return chosen;
    } finally {
      _drop(name);
    }
  }

  /// Fetches [name]'s models, then offers them or allows typing IDs.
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
        final key = await askKey(c.name, c.baseUrl, allowNone: true);
        if (key == null) return null;
        final next = c.toConfig()
          ..['protocol'] = p
          ..remove('discovery');
        config.setKey(next, key);
        _stage(c.name, next);
        return _choose(c.name, many: many);
      }
      return [ids];
    }

    while (true) {
      if (!c.ready(env)) {
        if (!await _stageKey(c)) return null;
        c = catalog.connection(c.name)!;
      }
      ui.say(
        c.discovery
            ? l('Fetching models from ${c.name}…', '正在从 ${c.name} 获取模型列表…')
            : l('${c.name} has no model list.', '${c.name} 不提供模型列表。'),
      );
      final d = await catalog.refresh(
        c,
        saveEndpoint: !_pending.containsKey(c.name),
      );
      c = catalog.connection(c.name)!;
      List<ModelEntry> models() => catalog.models(c);
      void trace() {
        for (final a in d.attempts) ui.say('  $a');
      }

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
          _stage(c.name, c.toConfig()..['discovery'] = 'off');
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
              Choice(l('Enter a different API key', '输入另一个 API 密钥'), 'key'),
            ],
          );
          if (next == 'manual') return typed();
          if (next != 'key' || !await _stageKey(c)) return null;
          c = catalog.connection(c.name)!;
        case 'auth':
          _rejected(c, status: d.attempts.lastOrNull?.split(' → ').last);
          final next = await ui.pick(l('What next?', '接下来？'), [
            Choice(l('Enter a different API key', '输入另一个 API 密钥'), 'key'),
            if (_pending.containsKey(c.name) && !providers.containsKey(c.name))
              Choice(l('Change the address or protocol', '返回修改地址或协议'), 'form'),
          ]);
          if (next == 'form') {
            _drop(c.name);
            final again = await addConnection(
              name: c.name,
              suggestBase: c.baseUrl,
              suggestProtocol: c.protocol,
            );
            if (again == null) return null;
            if (again.name != name)
              return _chooseAndSave(again.name, many: many);
            c = again;
            continue;
          }
          if (next != 'key' || !await _stageKey(c)) return null;
          c = catalog.connection(c.name)!;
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

  void _rejected(Connection c, {String? status}) {
    ui.say(
      l(
        '${c.name} rejected authentication${status == null ? '' : ' (HTTP $status)'}.',
        '${c.name} 鉴权失败${status == null ? '' : '（HTTP $status）'}。',
      ),
    );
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
    if (stored is Json) {
      final next = Json.from(stored);
      next['models'] = {
        ...?(stored['models'] as List?)?.cast<String>(),
        ...kept,
      }.toList();
      _stage(c.name, next);
    }
    for (final id in kept.skip(1)) {
      config.favor('${c.name}/$id');
    }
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
        if (problem?.contains('HTTP 401') == true ||
            problem?.startsWith('authentication') == true) {
          final current = catalog.connection(c.name)!;
          _rejected(current);
          if (!await _stageKey(current)) return [];
          continue;
        }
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
      final client = catalog.build(profile);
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
        for (final n in [..._pending.keys]) {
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
    ui.say(
      l(
        'Saved to ${config.file.path}. Switch models any time with /model.',
        '配置写入 ${config.file.path}。随时用 /model 切换模型。',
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
      (!t.inputIsTerminal &&
          (flags.containsKey('--provider') || flags.containsKey('--protocol')));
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

  final provider = canonicalProtocol(
    flags['--provider'] ?? flags['--protocol']!,
  );
  final existing = catalog.connection(provider);
  if (existing == null) {
    throw FormatException(
      'Unknown provider $provider. Use one of ${providers.keys.join(', ')}.',
    );
  }
  final variable = flags['--api-key-env'] ?? flags['--key-env'];
  if (variable != null &&
      (!goodVariable(variable) || config.credential(variable)))
    throw const FormatException(variableHint);
  final base = flags['--base-url'] == null
      ? existing.baseUrl
      : checkedEndpoint(flags['--base-url']!);
  final sameRoute = base == existing.baseUrl;
  final connection = sameRoute
      ? provider
      : config.connections.entries
                .where(
                  (entry) =>
                      entry.value['protocol'] == existing.protocol &&
                      entry.value['baseUrl'] == base &&
                      (variable == null ||
                          entry.value['apiKeyEnv'] == variable),
                )
                .firstOrNull
                ?.key ??
            suggestName(base, catalog.connections.map((c) => c.name));
  final saved = catalog.connection(connection);
  final next =
      saved?.toConfig() ?? {'protocol': existing.protocol, 'baseUrl': base};
  if (variable != null) {
    next
      ..remove('credential')
      ..remove('noAuth')
      ..['apiKeyEnv'] = variable;
    final key = env[variable];
    if (key != null && key.isNotEmpty) config.secrets.add(key);
  } else if (!quiet && (saved == null || !saved.ready(env))) {
    final key = await setup.askKey(
      connection,
      base,
      allowNone: !sameRoute || !existing.builtin,
    );
    if (key == null)
      throw const FormatException('Setup cancelled; nothing changed.');
    config.setKey(next, key);
  }
  config.validateConnection(next, connection);
  config.connections[connection] = next;
  final model =
      flags['--model'] ??
      saved?.models.firstOrNull ??
      (existing.builtin
          ? defaults(existing.protocol)['model'] as String
          : null);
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
  t.write(
    config.redact(l('Saved $chosen ($spec).\n', '已保存 $chosen（$spec）。\n')),
  );
  if (!catalog.connection(connection)!.ready(env)) {
    t.write('${catalog.keyRequired(connection)}\n');
  }
  return chosen;
}
