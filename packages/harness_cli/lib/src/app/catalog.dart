import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/orchestrator.dart' show TaskRole;
import 'package:flutter_agent_harness/policy_host.dart' show digest;
import 'package:flutter_agent_harness/credential_redaction.dart'
    show isCredentialText;
import 'package:path/path.dart' as p;
import 'config.dart';
import 'providers.dart';

const _protocolLabels = {
  'openai': 'OpenAI Chat',
  'openai-responses': 'OpenAI Responses',
  'anthropic': 'Anthropic',
  'gemini': 'Gemini',
};

/// Wire protocols a connection can speak: one per adapter in this build.
Map<String, String> get protocolNames => {
  for (final k in providers.keys) k: _protocolLabels[k] ?? k,
};

/// Other spellings accepted for a protocol, such as `openai-chat` in the
/// design and in other tools' configurations.
const protocolAliases = {'openai-chat': 'openai', 'chat': 'openai'};

/// [name] as an adapter key, accepting the spellings in [protocolAliases].
String canonicalProtocol(String name) => protocolAliases[name] ?? name;

/// Fields a model or alias may override. They never hold credentials.
const overrideFields = [
  'permissionMode',
  'stream',
  'limits',
  'contextWindow',
  'contextCompactionRatio',
  'maxOutputTokens',
  'prices',
  'instructionsFile',
];

/// Discovery results older than this are refreshed when the model list
/// opens. Newer ones are used as they are.
const staleAfter = Duration(hours: 24);

/// A place models are called through: a protocol, an endpoint and where the
/// key comes from. Built-in connections need no configuration.
class Connection {
  final String name, protocol, baseUrl;

  /// The environment variable holding the key; null for a local endpoint
  /// that takes none.
  final String? apiKeyEnv;
  final Json? storedCredential;
  final bool? noAuth;
  final bool builtin, discovery, stream;

  /// Model IDs added by hand.
  final List<String> models;
  const Connection({
    required this.name,
    required this.protocol,
    required this.baseUrl,
    required this.apiKeyEnv,
    this.storedCredential,
    this.noAuth,
    this.builtin = false,
    this.discovery = true,
    required this.stream,
    this.models = const [],
  });

  /// The opaque revision, unlike the key, can appear in the model cache.
  String get fingerprint =>
      '$protocol $baseUrl ${storedCredential?['revision'] ?? apiKeyEnv ?? '-'}';

  String get checkFingerprint =>
      '$fingerprint ${stream ? 'stream' : 'no-stream'}';

  bool get hasStoredKey =>
      storedCredential != null &&
      storedCredential!['baseUrl'] == baseUrl &&
      storedCredential!['protocol'] == protocol;

  String? key(Map<String, String> env) {
    if (keyless) return '';
    if (hasStoredKey) return storedCredential!['key'];
    final value = env[apiKeyEnv];
    return value == null || value.isEmpty ? null : value;
  }

  bool ready(Map<String, String> env) => key(env) != null;
  bool get keyless =>
      storedCredential == null &&
      apiKeyEnv == null &&
      (noAuth ?? loopback(baseUrl));

  String get auth => keyless
      ? 'none'
      : hasStoredKey
      ? 'stored'
      : apiKeyEnv != null
      ? 'environment'
      : 'required';

  Json toConfig() => {
    'protocol': protocol,
    'baseUrl': baseUrl,
    'apiKeyEnv': ?apiKeyEnv,
    'credential': ?storedCredential,
    'noAuth': ?noAuth,
    if (!discovery) 'discovery': 'off',
    'stream': stream,
    if (models.isNotEmpty) 'models': models,
  };

  String get kind {
    final origin = Uri.parse(baseUrl).origin;
    if (loopback(baseUrl)) return 'local';
    return providers[protocol] != null &&
            origin == Uri.parse(providers[protocol]!.$2).origin
        ? 'native'
        : 'gateway';
  }
}

bool loopback(String url) {
  final host = Uri.tryParse(url)?.host ?? '';
  return host == 'localhost' ||
      (InternetAddress.tryParse(host)?.isLoopback ?? false);
}

/// The same rule the HTTP transport applies: HTTPS, or plain HTTP on this
/// machine. Checked up front so a bad URL fails while it is being typed.
String checkedEndpoint(String raw) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      !(uri.scheme == 'https' || uri.scheme == 'http' && loopback(raw)))
    throw const FormatException(
      'Expected an HTTPS URL, or HTTP on localhost, without a query.',
    );
  return raw.trim().replaceFirst(RegExp(r'/+$'), '');
}

/// The protocol a base URL most likely speaks. Only a default: the user
/// can change it.
String guessProtocol(String url) {
  final host = Uri.tryParse(url)?.host ?? '';
  final guess = host.contains('anthropic')
      ? 'anthropic'
      : host.contains('generativelanguage')
      ? 'gemini'
      : 'openai';
  return providers.containsKey(guess) ? guess : providers.keys.first;
}

/// A short connection name from an endpoint, such as `openrouter` for
/// `https://openrouter.ai/api/v1`.
String suggestName(String url, Iterable<String> taken) {
  final host = Uri.tryParse(url)?.host ?? '';
  var base = 'gateway';
  if (loopback(url)) {
    base = 'local';
  } else {
    final labels = host
        .split('.')
        .where((s) => !['api', 'www', 'gateway', 'llm', 'ai'].contains(s))
        .toList();
    if (labels.length > 1) labels.removeLast();
    final first = labels.firstOrNull?.toLowerCase().replaceAll(
      RegExp(r'[^a-z0-9._-]'),
      '',
    );
    if (first != null && RegExp(r'^[a-z0-9]').hasMatch(first)) base = first;
  }
  if (base.length > 24) base = base.substring(0, 24);
  var name = base;
  for (var i = 2; taken.contains(name); i++) {
    name = '$base-$i';
  }
  return name;
}

/// Azure OpenAI lists no deployments and authenticates with an `api-key`
/// header the OpenAI adapter does not send, so it is not probed.
bool azure(String url) =>
    (Uri.tryParse(url)?.host ?? '').endsWith('.openai.azure.com');

/// Local model servers probed on the first run: Ollama and LM Studio.
const localServers = [
  ('Ollama', 'localhost', 11434),
  ('LM Studio', 'localhost', 1234),
];

/// The first local server accepting connections within [timeout], as
/// (label, base URL).
Future<(String, String)?> probeLocal({
  Duration timeout = const Duration(milliseconds: 200),
}) async {
  for (final (label, host, port) in localServers) {
    try {
      final socket = await Socket.connect(host, port, timeout: timeout);
      socket.destroy();
      return (label, 'http://$host:$port/v1');
    } on Object {
      continue;
    }
  }
  return null;
}

/// Whether [m] was released over a year before [now]. Only the endpoint's
/// own release date counts; a model without one is never called old.
bool olderThanAYear(ModelInfo m, DateTime now) =>
    m.created != null &&
    now.difference(DateTime.fromMillisecondsSinceEpoch(m.created! * 1000)) >
        const Duration(days: 365);

/// What a list endpoint said about one model. Every field but [id] is null
/// unless the endpoint itself reported it.
class ModelInfo {
  final String id;
  final String? name;
  final int? contextWindow, maxOutputTokens, created;

  /// US dollars per million tokens, as reported by the endpoint.
  final double? inputPrice, outputPrice;

  /// Why the list is filtered to leave this model out by default: `tools`
  /// (the endpoint says it takes no tool definitions) or `chat` (an
  /// embedding, speech, image or moderation model). Null when offered.
  final String? hidden;
  const ModelInfo(
    this.id, {
    this.name,
    this.contextWindow,
    this.maxOutputTokens,
    this.created,
    this.inputPrice,
    this.outputPrice,
    this.hidden,
  });
  ModelInfo hide(String reason) => ModelInfo(
    id,
    name: name,
    contextWindow: contextWindow,
    maxOutputTokens: maxOutputTokens,
    created: created,
    inputPrice: inputPrice,
    outputPrice: outputPrice,
    hidden: reason,
  );
  Json toJson() => {
    'id': id,
    if (name != null) 'name': name,
    if (hidden != null) 'hidden': hidden,
    if (contextWindow != null) 'contextWindow': contextWindow,
    if (maxOutputTokens != null) 'maxOutputTokens': maxOutputTokens,
    if (created != null) 'created': created,
    if (inputPrice != null) 'inputPrice': inputPrice,
    if (outputPrice != null) 'outputPrice': outputPrice,
  };
  static ModelInfo? fromJson(Object? j) {
    if (j is! Map || j['id'] is! String) return null;
    int? n(Object? v) => v is int && v > 0 ? v : null;
    double? d(Object? v) => v is num && v >= 0 ? v.toDouble() : null;
    return ModelInfo(
      j['id'],
      name: j['name'] is String ? j['name'] : null,
      contextWindow: n(j['contextWindow']),
      maxOutputTokens: n(j['maxOutputTokens']),
      created: n(j['created']),
      inputPrice: d(j['inputPrice']),
      outputPrice: d(j['outputPrice']),
      hidden: j['hidden'] is String ? j['hidden'] : null,
    );
  }
}

/// The outcome of asking a connection for its models.
///
/// `status` is one of `ok`, `empty`, `unsupported` (no list endpoint),
/// `auth` (key rejected), `forbidden` (listing refused, which may or may
/// not affect chat), `unavailable` (rate limit or server error), `offline`
/// (no response), `nokey` (the variable is not set) or `manual` (discovery
/// is turned off for this connection).
class Discovery {
  final String status;
  final List<ModelInfo> models;

  /// The rest of the upstream list, filtered out by default; each says why
  /// in [ModelInfo.hidden].
  final List<ModelInfo> others;
  final List<String> attempts;

  /// Set when the models were found under `/v1` below the configured URL.
  final String? baseUrl;
  const Discovery(
    this.status, {
    this.models = const [],
    this.others = const [],
    this.attempts = const [],
    this.baseUrl,
  });
  bool get listed => status == 'ok' || status == 'empty';
  int get hidden => others.length;
}

typedef HttpGet =
    Future<(int, String?)> Function(Uri url, Map<String, String> headers);

/// One GET without following redirects, so a key is never sent on to
/// another host. Bodies over 16 MB are refused.
Future<(int, String?)> httpGet(Uri url, Map<String, String> headers) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
  const deadline = Duration(seconds: 10);
  try {
    final req = await client.getUrl(url).timeout(deadline);
    req.followRedirects = false;
    headers.forEach(req.headers.set);
    req.headers.set('accept', 'application/json');
    final res = await req.close().timeout(deadline);
    if (res.statusCode != 200) return (res.statusCode, null);
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in res.timeout(deadline)) {
      if (bytes.length + chunk.length > 16 << 20)
        throw const FormatException('Model list too large.');
      bytes.add(chunk);
    }
    return (200, utf8.decode(bytes.takeBytes(), allowMalformed: true));
  } finally {
    client.close(force: true);
  }
}

typedef HttpPost = Future<(int, String?)> Function(Uri url, String body);

/// One small JSON POST to a local server, such as Ollama's `/api/show`.
Future<(int, String?)> httpPost(Uri url, String body) async {
  final client = HttpClient()
    ..connectionTimeout = const Duration(milliseconds: 500);
  const deadline = Duration(seconds: 2);
  try {
    final req = await client.postUrl(url).timeout(deadline);
    req.followRedirects = false;
    req.headers.contentType = ContentType.json;
    req.write(body);
    final res = await req.close().timeout(deadline);
    final text = await utf8.decoder.bind(res).join().timeout(deadline);
    return (res.statusCode, res.statusCode == 200 ? text : null);
  } finally {
    client.close(force: true);
  }
}

/// IDs an OpenAI-style list includes that cannot hold a chat: embeddings,
/// speech, images and moderation.
final _notChat = RegExp(
  r'(^|[-/_.])(text-embedding|embed|embedding|tts|whisper|dall-e|davinci|babbage|moderation|omni-moderation|transcribe|gpt-image|sora)([-/_.:]|$)',
  caseSensitive: false,
);

Map<String, String> _authHeaders(String protocol, String key) =>
    switch (protocol) {
      'anthropic' => {
        if (key.isNotEmpty) 'x-api-key': key,
        'anthropic-version': '2023-06-01',
      },
      'gemini' => {if (key.isNotEmpty) 'x-goog-api-key': key},
      _ => {if (key.isNotEmpty) 'authorization': 'Bearer $key'},
    };

/// Asks [c] for its models with [key], which goes only to [c]'s endpoint.
Future<Discovery> discover(
  Connection c,
  String key, {
  HttpGet get = httpGet,
  HttpPost post = httpPost,
}) async {
  final base = checkedEndpoint(c.baseUrl);
  final headers = _authHeaders(c.protocol, key);
  final attempts = <String>[];
  String show(Uri u) => '${u.origin}${u.path}';
  Future<(int, Object?)> fetch(Uri url) async {
    try {
      final (code, body) = await get(url, headers);
      attempts.add('GET ${show(url)} → $code');
      if (code != 200) return (code, null);
      try {
        return (200, jsonDecode(body ?? ''));
      } on FormatException {
        return (200, null);
      }
    } on TimeoutException {
      attempts.add('GET ${show(url)} → timeout');
      return (-1, null);
    } on SocketException catch (e) {
      attempts.add('GET ${show(url)} → ${e.osError?.message ?? 'no route'}');
      return (-1, null);
    } on TlsException {
      attempts.add('GET ${show(url)} → TLS error');
      return (-1, null);
    } on HttpException {
      attempts.add('GET ${show(url)} → connection closed');
      return (-1, null);
    }
  }

  Discovery failed(int code) => Discovery(switch (code) {
    -1 => 'offline',
    401 => 'auth',
    // Gemini answers a bad key with 400 API_KEY_INVALID.
    400 when c.protocol == 'gemini' => 'auth',
    403 => 'forbidden',
    408 || 429 || >= 500 when code != 501 => 'unavailable',
    _ => 'unsupported',
  }, attempts: attempts);

  final models = <ModelInfo>[], others = <ModelInfo>[];
  int? positive(Object? v) => v is int && v > 0 ? v : null;
  double? perMillion(Object? v) {
    final n = v is num ? v : (v is String ? num.tryParse(v) : null);
    return n == null || n < 0 ? null : n * 1000000;
  }

  int? epoch(Object? v) => v is int && v > 0
      ? v
      : v is String
      ? (DateTime.tryParse(v)?.millisecondsSinceEpoch ?? 0) ~/ 1000
      : null;

  switch (c.protocol) {
    case 'anthropic':
      String? after;
      for (var page = 0; page < 20; page++) {
        final url = Uri.parse(
          '$base/v1/models',
        ).replace(queryParameters: {'limit': '1000', 'after_id': ?after});
        final (code, body) = await fetch(url);
        if (code != 200) return failed(code);
        if (body is! Map || body['data'] is! List)
          return Discovery('unsupported', attempts: attempts);
        for (final m in body['data'] as List) {
          if (m is! Map || m['id'] is! String) continue;
          models.add(
            ModelInfo(
              m['id'],
              name: m['display_name'] is String ? m['display_name'] : null,
              created: epoch(m['created_at']),
              contextWindow: positive(m['max_input_tokens']),
              maxOutputTokens: positive(m['max_tokens']),
            ),
          );
        }
        if (body['has_more'] != true || body['last_id'] is! String) break;
        after = body['last_id'];
      }
    case 'gemini':
      String? token;
      for (var page = 0; page < 20; page++) {
        final url = Uri.parse(
          '$base/models',
        ).replace(queryParameters: {'pageSize': '1000', 'pageToken': ?token});
        final (code, body) = await fetch(url);
        if (code != 200) return failed(code);
        if (body is! Map || (body['models'] != null && body['models'] is! List))
          return Discovery('unsupported', attempts: attempts);
        for (final m in (body['models'] as List?) ?? const []) {
          if (m is! Map || m['name'] is! String) continue;
          final methods = m['supportedGenerationMethods'];
          final info = ModelInfo(
            (m['name'] as String).replaceFirst('models/', ''),
            name: m['displayName'] is String ? m['displayName'] : null,
            contextWindow: positive(m['inputTokenLimit']),
            maxOutputTokens: positive(m['outputTokenLimit']),
          );
          if (methods is List && !methods.contains('generateContent')) {
            others.add(info.hide('chat'));
          } else {
            models.add(info);
          }
        }
        if (body['nextPageToken'] is! String ||
            (body['nextPageToken'] as String).isEmpty)
          break;
        token = body['nextPageToken'];
      }
    default:
      // OpenAI and compatible gateways. A base URL without `/v1` is tried
      // with it when the first address has no list.
      final candidates = [
        base,
        if (!RegExp(r'/v\d+[a-z]*$').hasMatch(base)) '$base/v1',
      ];
      String? found;
      Object? body;
      var code = 0;
      for (final candidate in candidates) {
        (code, body) = await fetch(Uri.parse('$candidate/models'));
        if (code == 200 && body is Map && body['data'] is List) {
          found = candidate;
          break;
        }
        if (code != 200 && ![404, 405].contains(code)) break;
      }
      if (found == null) {
        return code == 200
            ? Discovery('unsupported', attempts: attempts)
            : failed(code);
      }
      for (final m in (body as Map)['data'] as List) {
        if (m is! Map || m['id'] is! String) continue;
        final id = m['id'] as String;
        final params = m['supported_parameters'];
        final pricing = m['pricing'];
        final info = ModelInfo(
          id,
          name: m['name'] is String && m['name'] != id ? m['name'] : null,
          created: positive(m['created']),
          contextWindow:
              positive(m['context_length']) ??
              positive(m['max_model_len']) ??
              positive(m['context_window']),
          maxOutputTokens: positive(
            (m['top_provider'] as Map?)?['max_completion_tokens'],
          ),
          inputPrice: pricing is Map ? perMillion(pricing['prompt']) : null,
          outputPrice: pricing is Map
              ? perMillion(pricing['completion'])
              : null,
        );
        if (_notChat.hasMatch(id)) {
          others.add(info.hide('chat'));
        } else if (params is List && !params.contains('tools')) {
          others.add(info.hide('tools'));
        } else {
          models.add(info);
        }
      }
      if (loopback(found)) await _ollamaContext(found, models, post);
      return Discovery(
        models.isEmpty ? 'empty' : 'ok',
        models: models,
        others: others,
        attempts: attempts,
        baseUrl: found == base ? null : found,
      );
  }
  return Discovery(
    models.isEmpty ? 'empty' : 'ok',
    models: models,
    others: others,
    attempts: attempts,
  );
}

/// Ollama's OpenAI-style list has no context lengths; its own `/api/show`
/// does. Asked only on this machine, for at most 30 models, and any
/// failure just leaves the length unknown.
Future<void> _ollamaContext(
  String base,
  List<ModelInfo> models,
  HttpPost post,
) async {
  final root = base.replaceFirst(RegExp(r'/v1$'), '');
  for (var i = 0; i < models.length && i < 30; i++) {
    final m = models[i];
    if (m.contextWindow != null) continue;
    try {
      final (code, body) = await post(
        Uri.parse('$root/api/show'),
        jsonEncode({'model': m.id}),
      );
      if (code != 200) return;
      final info = (jsonDecode(body ?? '') as Map)['model_info'];
      if (info is! Map) continue;
      final length = info.entries
          .where((e) => '${e.key}'.endsWith('.context_length'))
          .map((e) => e.value)
          .whereType<int>()
          .where((n) => n > 0)
          .firstOrNull;
      if (length == null) continue;
      models[i] = ModelInfo(
        m.id,
        name: m.name,
        contextWindow: length,
        maxOutputTokens: m.maxOutputTokens,
        created: m.created,
      );
    } on Object {
      return;
    }
  }
}

/// Discovered model lists, kept in the store so the picker opens at once
/// and still works offline. Holds model IDs and metadata, never keys.
class ModelCache {
  final File file;

  /// Applied to every string before the cache is written, so a key an
  /// endpoint echoes in its metadata (or in a model ID) never reaches disk.
  final String Function(String) redact;
  Json data = {'version': 1, 'connections': <String, dynamic>{}};
  ModelCache(this.file, {this.redact = _unchanged}) {
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is Map &&
          decoded['version'] == 1 &&
          decoded['connections'] is Map)
        data = Json.from(decoded);
    } on Object {
      // A missing or damaged cache is rebuilt on the next fetch.
      return;
    }
    // A cache written before scrubbing, or before a key was known, may
    // hold a key an endpoint echoed. Clean it before anything reads it,
    // keep every other record, and rewrite the file only if it changed.
    final before = jsonEncode(data);
    final clean = _scrub(data) as Json;
    if (jsonEncode(clean) == before) return;
    data = clean;
    try {
      _write();
    } on FileSystemException {
      // Read-only store: the cleaned copy is still what this run uses.
    }
  }

  Object? _scrub(Object? v) => switch (v) {
    String s => redact(s),
    Map m => <String, dynamic>{
      for (final e in m.entries) redact('${e.key}'): _scrub(e.value),
    },
    List l => [for (final x in l) _scrub(x)],
    _ => v,
  };
  Json get _all => data['connections'];

  /// The entry for [c], unless it was fetched from a different endpoint
  /// or with a different key variable.
  Json? entry(Connection c) {
    final e = _all[c.name];
    return e is Map && e['fingerprint'] == c.fingerprint ? Json.from(e) : null;
  }

  /// [c]'s offered models; with [all], the filtered ones after them.
  List<ModelInfo> models(Connection c, {bool all = false}) => [
    for (final m in [
      ...?(entry(c)?['models'] as List?),
      if (all) ...?(entry(c)?['others'] as List?),
    ])
      ?ModelInfo.fromJson(m),
  ];

  void record(Connection c, Discovery d, DateTime now) {
    final previous = entry(c);
    _all[c.name] = d.listed
        ? {
            'fingerprint': c.fingerprint,
            'fetchedAt': now.toUtc().toIso8601String(),
            'checkedAt': now.toUtc().toIso8601String(),
            'status': d.status,
            'hidden': d.hidden,
            'models': [for (final m in d.models) m.toJson()],
            'others': [for (final m in d.others) m.toJson()],
          }
        : {
            ...?previous,
            'fingerprint': c.fingerprint,
            'checkedAt': now.toUtc().toIso8601String(),
            'status': d.status,
            'attempts': d.attempts,
          };
    save();
  }

  void forget(String name) {
    final a = _all.remove(name), b = _checks.remove(name);
    if (a != null || b != null) save();
  }

  /// Models a check answered, per connection, kept only while the
  /// connection's [Connection.checkFingerprint] is unchanged.
  Json get _checks =>
      (data['verified'] is Map
              ? data['verified']
              : data['verified'] = <String, dynamic>{})
          as Json;

  bool verified(Connection c, String id) {
    final e = _checks[c.name];
    return e is Map &&
        e['fingerprint'] == c.checkFingerprint &&
        e['models'] is Map &&
        (e['models'] as Map).containsKey(id);
  }

  /// Records the outcome of an explicit check of [id] on [c]. A failure
  /// clears an earlier success.
  void check(Connection c, String id, {required bool ok, DateTime? at}) {
    var e = _checks[c.name];
    if (e is! Map ||
        e['fingerprint'] != c.checkFingerprint ||
        e['models'] is! Map) {
      if (!ok && e == null) return;
      e = _checks[c.name] = <String, dynamic>{
        'fingerprint': c.checkFingerprint,
        'models': <String, dynamic>{},
      };
    }
    final models = e['models'] as Map;
    if (ok) {
      models[id] = (at ?? DateTime.now()).toUtc().toIso8601String();
    } else {
      models.remove(id);
    }
    save();
  }

  void save() {
    data = _scrub(data) as Json;
    _write();
  }

  /// Replaces the file in one step: a temporary file, then a rename.
  void _write() {
    file.parent.createSync(recursive: true);
    final temp = File('${file.path}.$pid.tmp');
    temp.writeAsStringSync(jsonEncode(data), flush: true);
    temp.renameSync(file.path);
  }
}

String _unchanged(String s) => s;

/// A model the picker can offer: discovered, added by hand, or named in
/// the configuration.
class ModelEntry {
  final Connection connection;
  final ModelInfo info;

  /// `list` (discovered) or `manual`.
  final String source;
  const ModelEntry(this.connection, this.info, this.source);
  String get spec => '${connection.name}/${info.id}';
}

/// Connections, their models and the settings that apply to each.
class Catalog {
  final Settings config;
  final ModelCache cache;
  final HttpGet get;
  final HttpPost post;
  final DateTime Function() now;
  Catalog(this.config, {HttpGet? get, HttpPost? post, DateTime Function()? now})
    : cache = ModelCache(
        File(p.join(config.store.path, 'models-cache.json')),
        redact: config.redact,
      ),
      get = get ?? httpGet,
      post = post ?? httpPost,
      now = now ?? DateTime.now;
  Map<String, String> get env => config.host.environment;

  /// Built-in connections first, then configured ones. A configured
  /// connection with a built-in name replaces it.
  List<Connection> get connections {
    final out = <String, Connection>{};
    for (final n in providers.keys) {
      final d = defaults(n);
      out[n] = Connection(
        name: n,
        protocol: n,
        baseUrl: d['baseUrl'],
        apiKeyEnv: null,
        builtin: true,
        stream: d['stream'],
      );
    }
    for (final MapEntry(:key, :value) in config.connections.entries) {
      final c = value as Map;
      out[key] = Connection(
        name: key,
        protocol: canonicalProtocol(c['protocol']),
        baseUrl: c['baseUrl'],
        apiKeyEnv: c['apiKeyEnv'],
        storedCredential: c['credential'],
        noAuth: c['noAuth'],
        discovery: c['discovery'] != 'off',
        stream: c['stream'] ?? canonicalProtocol(c['protocol']) != 'openai',
        models: [...?(c['models'] as List?)?.cast<String>()],
      );
    }
    return out.values.toList();
  }

  Connection? connection(String name) =>
      connections.where((c) => c.name == name).firstOrNull;

  /// Configured connections and the active connection.
  List<Connection> visible({String? using}) => [
    for (final c in connections)
      if (!c.builtin || using == c.name) c,
  ];

  /// The connection and model ID in [spec], when it names a connection.
  (Connection, String)? split(String spec) {
    final i = spec.indexOf('/');
    if (i <= 0 || i == spec.length - 1) return null;
    final c = connection(spec.substring(0, i));
    return c == null ? null : (c, spec.substring(i + 1));
  }

  Json get overrides => config.modelSettings;

  /// Every model [c] can offer, newest first when the endpoint said.
  /// With [all], models the list filters out by default come too, marked
  /// by [ModelInfo.hidden].
  List<ModelEntry> models(Connection c, {bool all = false}) {
    final seen = <String>{};
    final out = <ModelEntry>[];
    final listed = cache.models(c, all: all)
      ..sort((a, b) {
        // Filtered models come after the offered ones.
        final shown = (a.hidden == null ? 0 : 1) - (b.hidden == null ? 0 : 1);
        if (shown != 0) return shown;
        final byDate = (b.created ?? 0).compareTo(a.created ?? 0);
        return byDate != 0 ? byDate : a.id.compareTo(b.id);
      });
    for (final m in listed) {
      if (seen.add(m.id)) out.add(ModelEntry(c, m, 'list'));
    }
    final named = [
      ...c.models,
      for (final spec in [
        ...config.favorites,
        ...overrides.keys,
        for (final a in config.aliases.values) (a as Map)['model'] as String,
        ?config.defaultModel,
      ])
        if (spec.startsWith('${c.name}/')) spec.substring(c.name.length + 1),
    ];
    for (final id in named) {
      if (id.isNotEmpty && seen.add(id))
        out.add(ModelEntry(c, ModelInfo(id), 'manual'));
    }
    return out;
  }

  ModelInfo? info(Connection c, String id) =>
      cache.models(c, all: true).where((m) => m.id == id).firstOrNull;

  /// Whether an explicit check of [id] on [c] succeeded with the
  /// connection's current settings.
  bool verified(Connection c, String id) => cache.verified(c, id);

  /// Hidden models of [c] the endpoint listed.
  int hiddenCount(Connection c) =>
      cache.models(c, all: true).where((m) => m.hidden != null).length;

  bool stale(Connection c) {
    if (!c.discovery) return false;
    final at = DateTime.tryParse(cache.entry(c)?['checkedAt'] ?? '');
    return at == null || now().difference(at) > staleAfter;
  }

  bool hasList(Connection c) => cache.entry(c)?['fetchedAt'] != null;

  /// Fetches [c]'s models and caches them. A failure keeps the last good
  /// list and records why it could not be refreshed.
  Future<Discovery> refresh(Connection c, {bool saveEndpoint = true}) async {
    if (!c.discovery) return const Discovery('manual');
    final key = c.key(env);
    if (key == null) {
      return const Discovery('nokey');
    }
    if (key.isNotEmpty) config.secrets.add(key);
    Discovery d;
    if (azure(c.baseUrl)) {
      d = const Discovery(
        'unsupported',
        attempts: ['Azure OpenAI does not list deployments; not probed'],
      );
      cache.record(c, d, now());
      return d;
    }
    try {
      d = await discover(c, key, get: get, post: post);
    } on FormatException catch (e) {
      // An endpoint the transport would refuse, such as plain HTTP to
      // another machine.
      d = Discovery('unsupported', attempts: [e.message]);
    }
    // A refresh started before a key or endpoint edit must not update
    // the newer connection, or overwrite its cache entry on completion.
    final current = connection(c.name);
    if (current?.fingerprint != c.fingerprint) return d;
    var target = c;
    if (d.baseUrl != null && config.connections.containsKey(c.name)) {
      final stored = config.connections[c.name] as Json;
      stored['baseUrl'] = d.baseUrl;
      // Discovery validated the /v1 suffix on the same endpoint.
      if (c.hasStoredKey) stored['credential']['baseUrl'] = d.baseUrl;
      if (saveEndpoint && config.pendingConnections.isEmpty) config.save();
      target = connection(c.name)!;
    }
    cache.record(target, d, now());
    return d;
  }

  /// Fetches every visible connection that has no list yet, at the same
  /// time. Stale lists are left for [refreshStale].
  Future<void> fetchMissing({String? using}) => Future.wait([
    for (final c in visible(using: using))
      if (c.discovery && c.ready(env) && cache.entry(c) == null) refresh(c),
  ]);

  Future<void> refreshStale({String? using}) => Future.wait([
    for (final c in visible(using: using))
      if (c.ready(env) && stale(c)) refresh(c),
  ]);

  /// The settings a session uses for [spec]: a `connection/model` pair or an
  /// alias. Metadata the endpoint reported fills gaps the user left; the
  /// user's own values always win.
  Json resolve(String spec) {
    final alias = config.aliases[spec];
    if (alias is Map) {
      final base = resolve(alias['model']);
      return {
        ...base,
        for (final k in overrideFields)
          if (alias.containsKey(k)) k: alias[k],
        'profile': spec,
      };
    }
    final parts = split(spec);
    if (parts == null) {
      final i = spec.indexOf('/');
      throw FormatException(
        i > 0
            ? 'Unknown connection ${spec.substring(0, i)}. Run harness connect list.'
            : 'Unknown model $spec.',
      );
    }
    final (c, id) = parts;
    final found = info(c, id);
    final own = overrides[spec] is Map ? overrides[spec] as Map : const {};
    return {
      'provider': c.protocol,
      'connection': c.name,
      'model': id,
      'baseUrl': c.baseUrl,
      'apiKeyEnv': c.apiKeyEnv,
      'stream': c.stream,
      'permissionMode': config.defaultPermissionMode,
      if (found?.contextWindow != null) 'contextWindow': found!.contextWindow,
      if (found?.inputPrice != null && found?.outputPrice != null)
        'prices': {
          'currency': 'USD',
          'inputPerMillion': found!.inputPrice,
          'outputPerMillion': found.outputPrice,
        },
      for (final k in overrideFields)
        if (own.containsKey(k)) k: own[k],
    };
  }

  /// Passes the connection key straight to its client, outside the profile
  /// and session metadata.
  String? keyFor(Json profile) {
    if (profile['provider'] == 'scripted') return '';
    final c = connection(profile['connection']);
    if (c == null ||
        c.baseUrl != profile['baseUrl'] ||
        c.protocol != profile['provider'])
      return null;
    return c.key(env);
  }

  String keyRequired(String? name) =>
      'API key required for ${name ?? 'this connection'}. Run harness init or /connect ${name ?? ''}.';

  ModelClient build(Json profile) {
    final key = keyFor(profile);
    if (key == null) throw FormatException(keyRequired(profile['connection']));
    if (key.isNotEmpty) config.secrets.add(key);
    return config.host.clients.build(profile, env, apiKey: key);
  }

  /// Resolve trusted registrations without discovering models over the network.
  List<TaskRole> resolveSubagentRoles() => [
    for (final entry in config.subagentRoles.entries)
      _resolveSubagentRole(entry.key, entry.value as Json),
  ];

  TaskRole _resolveSubagentRole(String name, Json role) {
    final spec = role['model'] as String;
    final alias = config.aliases[spec] as Json?;
    final parts = split(alias?['model'] ?? spec);
    if (parts == null ||
        !models(
          parts.$1,
          all: true,
        ).any((entry) => entry.info.id == parts.$2)) {
      throw const FormatException('Unknown model in subagentRoles.');
    }
    final profile = resolve(spec);
    final connection = parts.$1;
    final instructionsPath = profile.remove('instructionsFile') as String?;
    final String instructions;
    try {
      instructions = [
        if (instructionsPath != null)
          File(config.paths.absolute(instructionsPath)).readAsStringSync(),
        role['instructions'] as String,
      ].join('\n\n');
    } on FileSystemException {
      throw const FormatException('Cannot read subagent model instructions.');
    }
    final description = role['description'] as String?;
    final key = keyFor(profile);
    if ([name, parts.$2, instructions, ?description].any(
      (text) =>
          isCredentialText(text) ||
          config.redact(text) != text ||
          key != null && key.isNotEmpty && text.contains(key),
    )) {
      throw const FormatException(
        'Credentials are forbidden in subagent role fields.',
      );
    }
    final level = role['thinkingLevel'] as String?;
    final outputReserve = profile['maxOutputTokens'] as int? ?? 8192;
    return TaskRole(
      name: name,
      model: '${connection.name}/${parts.$2}',
      instructions: instructions,
      description: description,
      tools: (role['tools'] as List?)?.cast<String>(),
      thinkingLevel: level == null ? null : ThinkingLevel.values.byName(level),
      modelRevision: digest({
        'connection': connection.checkFingerprint,
        'stream': profile['stream'],
        if (profile['provider'] == 'anthropic' && level == null)
          'thinkingBudget': int.tryParse(
            env['ANTHROPIC_THINKING_BUDGET'] ?? '',
          ),
      }),
      prices: profile['prices'] as Json?,
      outputReserve: outputReserve,
      createClient: (_, brief, thinking) {
        if (key == null) throw ToolFailure('taskModelCredentialsUnavailable');
        if (key.isNotEmpty) config.secrets.add(key);
        return config.host.clients.build(
          {
            ...profile,
            'maxOutputTokens': outputReserve,
            'instructions': brief,
            if (thinking != null) 'thinkingLevel': thinking,
          },
          env,
          apiKey: key,
        );
      },
    );
  }

  /// Every spec the user can name: aliases, then each model of each visible
  /// connection.
  List<String> known({String? using}) => [
    ...config.aliases.keys,
    for (final c in visible(using: using))
      for (final m in models(c)) m.spec,
  ];

  /// Specs matching [query]: an exact alias or spec, else every model whose
  /// ID or spec contains it, else a subsequence match.
  List<String> match(String query, {String? using}) {
    final q = query.toLowerCase();
    final all = known(using: using);
    if (all.contains(query)) return [query];
    final exact = all.where((s) => s.split('/').skip(1).join('/') == query);
    if (exact.isNotEmpty) {
      final mine = exact.where((s) => s.startsWith('$using/'));
      return (mine.isNotEmpty ? mine : exact).toList();
    }
    final contains = all.where((s) => s.toLowerCase().contains(q)).toList();
    if (contains.isNotEmpty) return contains;
    return all.where((s) => fuzzy(s, q)).toList();
  }
}

/// Whether every word of [query] appears in [text] in order, letters
/// possibly apart: `son55` matches `claude-sonnet-5-5`.
bool fuzzy(String text, String query) {
  final t = text.toLowerCase();
  for (final word in query.toLowerCase().split(RegExp(r'\s+'))) {
    var i = 0;
    for (final ch in word.split('')) {
      i = t.indexOf(ch, i);
      if (i < 0) return false;
      i++;
    }
  }
  return true;
}

/// `200k`, `1M`, or `—` when the endpoint did not say.
String windowLabel(int? n) => n == null
    ? '—'
    : n >= 1000000 && n % 1000000 == 0
    ? '${n ~/ 1000000}M'
    : n >= 1000
    ? '${(n / 1000).round()}k'
    : '$n';

String priceLabel(ModelInfo m) {
  String f(double v) => v == 0
      ? '0'
      : v < 1
      ? v.toStringAsFixed(2)
      : v == v.roundToDouble()
      ? v.toStringAsFixed(0)
      : v.toStringAsFixed(2);
  return m.inputPrice == null || m.outputPrice == null
      ? '—'
      : '\$${f(m.inputPrice!)} / \$${f(m.outputPrice!)}';
}
