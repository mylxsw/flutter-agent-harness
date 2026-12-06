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
  const Choice(
    this.label,
    this.value, {
    this.detail = '',
    this.heading = false,
  });
}

/// What the setup flows need from a screen: the full-screen UI answers with
/// overlays, the line UI with numbered prompts. Every method returns null
/// when the user cancels.
abstract class SetupUi {
  Lang get l;
  void say(String text);
  Future<String?> text(String prompt, {String fallback = ''});
  Future<String?> pick(
    String title,
    List<Choice> choices, {
    String? initial,
    String hint = '',
  });

  /// Chooses one of [models], or a typed ID turned into a spec by [custom].
  Future<String?> pickModel(
    String title,
    List<ModelEntry> models, {
    String? initial,
    required String Function(String id) custom,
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
  Future<String?> text(String prompt, {String fallback = ''}) async {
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
  }) async {
    final numbered = <Choice>[];
    say('$title${hint.isEmpty ? '' : '  ($hint)'}');
    for (final c in choices) {
      if (c.heading) {
        say('  ${c.label}');
      } else {
        numbered.add(c);
        say(
          '   ${numbered.length}. ${c.label}${c.detail.isEmpty ? '' : '  ${c.detail}'}',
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
          .where((c) => c.value == answer || c.label == answer)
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
  }) async {
    var shown = models.length <= 20 ? models : <ModelEntry>[];
    say(title);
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
}

/// First-run setup, `harness init`, `/connect` and the fallbacks when a
/// model list cannot be fetched.
class Setup {
  final Settings config;
  final Catalog catalog;
  final SetupUi ui;
  Setup(this.config, this.catalog, this.ui);
  Lang get l => ui.l;
  Map<String, String> get env => config.host.environment;

  /// The connections to start from: ready ones first, then built-in ones
  /// still missing a key, then ways to add another. Returns a connection
  /// name, `scripted` for the demo, or null.
  Future<String?> pickConnection({bool demo = false}) async {
    final all = catalog.connections.where(
      (c) => c.name != 'openai-responses' || !c.builtin,
    );
    final ready = all.where((c) => c.ready(env)).toList();
    final missing = all.where((c) => !c.ready(env)).toList();
    String describe(Connection c) =>
        '${protocolNames[c.protocol]}${c.builtin ? '' : ' · ${safeUrl(c.baseUrl)}'} · ${c.keyless
            ? l('no key needed', '无需密钥')
            : c.ready(env)
            ? '${c.apiKeyEnv} ✓'
            : l('needs ${c.apiKeyEnv}', '需要 ${c.apiKeyEnv}')}';
    final choices = [
      if (ready.isNotEmpty) Choice(l('Key found', '检测到密钥'), '', heading: true),
      for (final c in ready) Choice(c.name, c.name, detail: describe(c)),
      if (missing.isNotEmpty)
        Choice(l('No key found', '未检测到密钥'), '', heading: true),
      for (final c in missing) Choice(c.name, c.name, detail: describe(c)),
      Choice(l('Other', '其他'), '', heading: true),
      if (catalog.connection('local') == null)
        Choice(
          l('Local model', '本地模型'),
          ':local',
          detail: l(
            'Ollama at http://localhost:11434/v1',
            'Ollama · http://localhost:11434/v1',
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
    ];
    final picked = await ui.pick(
      l('Choose a connection', '选择连接'),
      choices,
      initial: ready.firstOrNull?.name ?? missing.firstOrNull?.name,
      hint: l('models are fetched from it next', '下一步会自动获取它的模型列表'),
    );
    if (picked == ':custom') return (await addConnection())?.name;
    if (picked == ':local') {
      return (await addConnection(
        base: 'http://localhost:11434/v1',
        protocol: 'openai',
        name: suggestName(
          'http://localhost',
          catalog.connections.map((c) => c.name),
        ),
        keyless: true,
      ))?.name;
    }
    return picked;
  }

  /// Adds a gateway or local endpoint. Only the base URL has to be typed;
  /// the protocol, name and key variable have defaults derived from it.
  Future<Connection?> addConnection({
    String? base,
    String? protocol,
    String? name,
    bool keyless = false,
  }) async {
    while (base == null) {
      final typed = await ui.text(
        l(
          'Base URL (for example https://openrouter.ai/api/v1)',
          'Base URL（例如 https://openrouter.ai/api/v1）',
        ),
      );
      if (typed == null) return null;
      try {
        base = checkedEndpoint(typed);
      } on FormatException catch (e) {
        ui.say(e.message);
      }
    }
    protocol ??= await ui.pick(l('Protocol', '协议'), [
      for (final p in protocolNames.entries)
        Choice(
          p.value,
          p.key,
          detail: p.key == guessProtocol(base)
              ? l('guessed from the URL', '根据地址推断')
              : '',
        ),
    ], initial: guessProtocol(base));
    if (protocol == null) return null;
    final names = catalog.connections.map((c) => c.name).toSet();
    while (name == null) {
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
    String? variable;
    if (!keyless) {
      final local = loopback(base);
      final found = [
        for (final k in env.keys)
          if (RegExp(r'_(API_KEY|KEY|TOKEN)$').hasMatch(k) &&
              env[k]!.isNotEmpty)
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
          fallback: local ? '' : suggestKeyVariable(name),
        );
        if (typed == null) return null;
        if (typed.isEmpty && local) break;
        if (goodVariable(typed) && !env.values.contains(typed)) {
          variable = typed;
          break;
        }
        ui.say(variableHint);
      }
      if (variable != null && (env[variable] ?? '').isEmpty)
        ui.say(
          l(
            '$variable is not set in this shell. The connection is saved; export it and restart harness to fetch models.',
            '当前 shell 里没有设置 $variable。连接会先保存，export 之后重启 harness 即可获取模型。',
          ),
        );
    }
    config.connections[name] = <String, dynamic>{
      'protocol': protocol,
      'baseUrl': base,
      'apiKeyEnv': ?variable,
    };
    config.save();
    ui.say(l('Saved connection $name.', '已保存连接 $name。'));
    return catalog.connection(name);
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

  /// Fetches [name]'s models and lets the user choose one. When there is no
  /// list, explains why and falls back to typing IDs.
  Future<String?> chooseModel(String name) async {
    var c = catalog.connection(name)!;
    while (true) {
      if (!c.ready(env)) return missingKey(c);
      ui.say(l('Fetching models from ${c.name}…', '正在从 ${c.name} 获取模型列表…'));
      final d = await catalog.refresh(c);
      c = catalog.connection(c.name)!;
      final title = l('Choose a model · ${c.name}', '选择模型 · ${c.name}');
      List<ModelEntry> models() => catalog.models(c);
      String custom(String id) => '${c.name}/$id';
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
          final list = models();
          return ui.pickModel(
            title,
            list,
            initial: recommended(c, list),
            custom: custom,
          );
        case 'manual':
          final list = models();
          if (list.isEmpty) return manual(c);
          return ui.pickModel(
            title,
            list,
            initial: recommended(c, list),
            custom: custom,
          );
        case 'empty':
          ui.say(
            l(
              '${c.name} listed no chat models${d.hidden == 0 ? '' : ' (${d.hidden} hidden: no chat or tool support)'}.${c.kind == 'local' ? ' Pull one first, for example: ollama pull qwen3:14b' : ''}',
              '${c.name} 没有列出可对话的模型${d.hidden == 0 ? '' : '（${d.hidden} 个因不支持对话或工具调用被隐藏）'}。${c.kind == 'local' ? '先拉取一个，例如：ollama pull qwen3:14b' : ''}',
            ),
          );
          return manual(c);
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
          return manual(c);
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
          if (next == 'manual') return manual(c);
          if (next != 'key' || !await changeKey(c)) return null;
          c = catalog.connection(c.name)!;
        case 'auth':
          ui.say(
            l(
              '✗ ${c.name} rejected the key in ${c.apiKeyEnv} (401). Common causes: an expired key, a key for another service, or a gateway that expects a different variable.',
              '✗ ${c.name} 拒绝了 ${c.apiKeyEnv} 里的密钥（401）。常见原因：密钥过期、用了别家服务的密钥、网关需要另一个变量。',
            ),
          );
          if (c.keyless || !await changeKey(c)) return null;
          c = catalog.connection(c.name)!;
        case 'nokey':
          return missingKey(c);
        default:
          // offline or unavailable
          ui.say(
            d.status == 'offline'
                ? l('● Could not reach ${c.name}', '● 连不上 ${c.name}')
                : l(
                    '● ${c.name} is busy or failing (rate limit or server error)',
                    '● ${c.name} 暂时不可用（限流或服务端错误）',
                  ),
          );
          trace();
          final cached = models();
          if (catalog.hasList(c) && cached.isNotEmpty) {
            ui.say(l('Using the list fetched earlier.', '先使用之前获取的模型列表。'));
            return ui.pickModel(
              title,
              cached,
              initial: recommended(c, cached),
              custom: custom,
            );
          }
          final next = await ui.pick(l('What next?', '接下来？'), [
            Choice(l('Retry', '重试'), 'retry'),
            Choice(l('Add model IDs by hand', '手动填写模型 ID'), 'manual'),
          ]);
          if (next == 'manual') return manual(c);
          if (next != 'retry') return null;
      }
    }
  }

  Future<bool> changeKey(Connection c) async {
    final typed = await ui.text(
      l('API key environment variable', 'API key 所在的环境变量名'),
      fallback: c.apiKeyEnv ?? '',
    );
    if (typed == null || typed == c.apiKeyEnv) return false;
    if (!goodVariable(typed) || env.values.contains(typed)) {
      ui.say(variableHint);
      return false;
    }
    config.connections[c.name] = <String, dynamic>{
      ...?config.connections[c.name] as Json?,
      'protocol': c.protocol,
      'baseUrl': c.baseUrl,
      'apiKeyEnv': typed,
    };
    config.save();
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
  /// happens only when the user chooses it.
  Future<String?> manual(Connection c) async {
    final typed = await ui.text(
      l(
        'Model IDs (separate several with commas or spaces)',
        '模型 ID（可以一次输入多个，用逗号或空格分隔）',
      ),
    );
    if (typed == null) return null;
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
    for (final id in ids) {
      final problem = await probe('${c.name}/$id');
      if (problem == null) {
        ui.say('  ✓ $id');
        kept.add(id);
        continue;
      }
      ui.say('  ✗ $id  $problem');
      final keep = await ui.pick(l('Keep $id?', '保留 $id 吗？'), [
        Choice(l('Remove it', '移除'), 'remove'),
        Choice(l('Keep it anyway', '仍然保留'), 'keep'),
      ]);
      if (keep == 'keep') kept.add(id);
    }
    return kept;
  }

  /// Sends one minimal request to [spec]. Returns null when it answered,
  /// else why it did not.
  Future<String?> probe(String spec) async {
    final profile = catalog.resolve(spec)..['maxOutputTokens'] = 16;
    try {
      final client = config.host.clients.build(profile, env);
      await client
          .stream(
            [
              {'role': 'user', 'text': 'Reply with OK.'},
            ],
            const {},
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
  /// connection, then a model from its list.
  Future<String?> run({bool firstRun = false}) async {
    final name = await pickConnection(demo: firstRun);
    if (name == null) return null;
    if (name == 'scripted') return name;
    final spec = await chooseModel(name);
    if (spec == null) return null;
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
        'Saved to ${config.file.path} · only key variable names are stored. Switch models any time with /model.',
        '已写入 ${config.file.path} · 只保存密钥变量名。随时用 /model 切换模型。',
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
