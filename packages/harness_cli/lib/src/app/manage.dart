import 'dart:convert';
import 'catalog.dart';
import 'config.dart';

/// `harness connect …`, `harness models …` and `harness config set
/// default …`: the same setup as the interactive flows, for scripts.
Future<int> manage(Settings config, List<String> words) async {
  final t = config.host.terminal, flags = config.flags;
  final env = config.host.environment;
  final catalog = Catalog(config);
  void out(String s) => t.write('${config.redact(s)}\n');
  String summary(Discovery d) =>
      '${d.status}${d.listed ? ' (${d.models.length} models${d.hidden == 0 ? '' : ', ${d.hidden} hidden'})' : ''}';
  switch (words) {
    case ['connect', 'list']:
      for (final c in catalog.connections) {
        final e = catalog.cache.entry(c);
        final row = {
          'name': c.name,
          ...config.displayConnection(c),
          'cachedModels': catalog.cache.models(c).length,
          'fetchedAt': ?e?['fetchedAt'],
          'lastStatus': ?e?['status'],
        };
        out(
          flags.containsKey('--json')
              ? jsonEncode(row)
              : '${c.name.padRight(18)} ${protocolNames[c.protocol]!.padRight(16)} ${safeUrl(c.baseUrl)}  ${c.auth}  ${c.discovery ? '${row['cachedModels']} cached${e?['status'] == null ? '' : ', last ${e!['status']}'}' : 'added by hand'}',
        );
      }
    case ['connect', 'add', final name]:
      checkedName(name);
      if (config.connections.containsKey(name) && !flags.containsKey('--force'))
        throw FormatException(
          'Connection $name exists; pass --force to replace it.',
        );
      final url = flags['--base-url'];
      if (url == null) throw const FormatException('Pass --base-url.');
      final base = checkedEndpoint(url);
      final protocol = canonicalProtocol(
        flags['--protocol'] ?? guessProtocol(base),
      );
      if (!protocolNames.containsKey(protocol))
        throw FormatException(
          'Unknown protocol $protocol. Use one of ${protocolNames.keys.join(', ')}.',
        );
      final variable = flags['--key-env'] ?? flags['--api-key-env'];
      if (variable != null &&
          (!goodVariable(variable) || config.credential(variable)))
        throw const FormatException(variableHint);
      if (variable == null && !loopback(base)) {
        throw const FormatException(
          'Run harness init to enter an API key, or pass an explicit --key-env reference.',
        );
      }
      final key = env[variable];
      if (key != null && key.isNotEmpty) config.secrets.add(key);
      final models = [
        for (final m in (flags['--models'] ?? '').split(RegExp(r'[,\s]+')))
          if (m.isNotEmpty) m,
      ];
      final noDiscovery = flags.containsKey('--no-discovery') || azure(base);
      config.connections[name] = <String, dynamic>{
        'protocol': protocol,
        'baseUrl': base,
        'apiKeyEnv': ?variable,
        if (noDiscovery) 'discovery': 'off',
        if (models.isNotEmpty) 'models': models,
      };
      config.validateConnection(config.connections[name], name);
      config.save();
      out('Saved connection $name.');
      if (azure(base))
        out(
          'Azure OpenAI lists no deployments: pass them with --models. Its api-key header is not supported by the OpenAI adapter yet.',
        );
      if (noDiscovery) return 0;
      final c = catalog.connection(name)!;
      final d = await catalog.refresh(c);
      out('Models: ${summary(d)}');
      for (final a in d.attempts) {
        out('  $a');
      }
      if (d.status == 'unsupported') {
        config.connections[name]['discovery'] = 'off';
        config.save();
        out(
          'This endpoint has no model list. Add IDs with --models, or use connection/MODEL directly.',
        );
      }
    case ['connect', 'remove', final name]:
      if (config.connections.remove(name) == null)
        throw FormatException('No configured connection named $name.');
      final gone = {
        for (final MapEntry(:key, :value) in config.aliases.entries)
          if ((value['model'] as String).startsWith('$name/')) key,
      };
      bool stale(String spec) =>
          spec.startsWith('$name/') || gone.contains(spec);
      config.aliases.removeWhere((k, _) => gone.contains(k));
      config.data['favorites'] = [
        for (final f in config.favorites)
          if (!stale(f)) f,
      ];
      config.modelSettings.removeWhere((k, _) => k.startsWith('$name/'));
      if (config.defaultModel case final d? when stale(d))
        config.data.remove('defaultModel');
      config.save();
      catalog.cache.forget(name);
      out('Removed connection $name.');
    case ['models', ...final rest] when rest.length <= 2:
      final named = rest.isEmpty ? null : catalog.connection(rest.first);
      final query = named == null ? rest.join(' ') : rest.skip(1).join(' ');
      final targets = named != null ? [named] : catalog.visible();
      if (flags.containsKey('--refresh')) {
        for (final c in targets.where((c) => c.ready(env))) {
          final d = await catalog.refresh(c);
          t.writeError('${c.name}: ${summary(d)}\n');
        }
      } else {
        await catalog.fetchMissing();
      }
      // A refresh may have corrected a base URL, so look them up again.
      for (final c in [for (final c in targets) catalog.connection(c.name)!]) {
        for (final m in catalog.models(c)) {
          if (query.isNotEmpty && !fuzzy(m.spec, query)) continue;
          out(
            flags.containsKey('--json')
                ? jsonEncode({
                    'spec': m.spec,
                    'connection': c.name,
                    ...m.info.toJson(),
                    'source': m.source,
                  })
                : '${m.spec.padRight(48)} ${windowLabel(m.info.contextWindow).padLeft(6)}  ${priceLabel(m.info)}${m.source == 'manual' ? '  manual' : ''}',
          );
        }
      }
    case ['config', 'set', 'default', final spec]:
      catalog.resolve(spec);
      config.data['defaultModel'] = spec;
      config.favor(spec);
      config.save();
      out('Default model: $spec');
    default:
      throw const FormatException('Unknown command. See harness --help.');
  }
  if (config.backup != null)
    t.writeError(
      'Upgraded the configuration; the previous file is at ${config.backup}.\n',
    );
  return 0;
}
