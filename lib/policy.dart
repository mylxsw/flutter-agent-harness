import 'runtime.dart';

const defaultBlocklist = {'sudo', 'su', 'doas', 'pkexec', 'runas'};
const launchers = {
  'sh',
  'bash',
  'zsh',
  'dash',
  'ksh',
  'fish',
  'csh',
  'tcsh',
  'cmd',
  'powershell',
  'pwsh',
  'env',
  'xargs',
  'nohup',
  'nice',
  'timeout',
  'time',
  'watch',
  'script',
  'busybox',
};
String parseTier(String tier) {
  if (!['safe', 'semi_auto', 'yolo'].contains(tier))
    throw FormatException('Choose --tier safe, semi_auto or yolo');
  return tier;
}

bool bounded(Json scope) {
  bool wild(String s) => s.contains('*') || s.contains('?');
  if (scope['kind'] == 'path')
    return !['.', './', '/', ''].contains(scope['path']) &&
        !wild(scope['path']);
  if (scope['kind'] != 'command') return false;
  final args = scope['argsPrefix'] as List;
  final name = (scope['executable'] as String).toLowerCase().replaceFirst(
    RegExp(r'\.exe$'),
    '',
  );
  return scope['local'] != true &&
      !name.contains('/') &&
      !name.contains('\\') &&
      !launchers.contains(name) &&
      !launchers.contains(
        (scope['resolved'] as String? ?? '')
            .replaceAll(r'\', '/')
            .split('/')
            .last
            .toLowerCase()
            .replaceFirst(RegExp(r'\.exe$'), ''),
      ) &&
      !wild(name) &&
      args.isNotEmpty &&
      args.every(
        (a) =>
            !wild(a) &&
            !{
              '-c',
              '-e',
              '--eval',
              '--exec',
              '-command',
              '-encodedcommand',
              '/c',
              '/k',
            }.contains(a.toLowerCase()),
      ) &&
      scope['overrides'] != true &&
      scope['batch'] != true;
}

bool matches(
  Json rule,
  Json resource,
  String role,
  String tool,
  bool foldCase, [
  int major = 1,
]) {
  if (rule['role'] != null && rule['role'] != role ||
      rule['tool'] != null && rule['tool'] != tool ||
      rule['toolMajor'] != null && rule['toolMajor'] != major)
    return false;
  final s = rule['scope'];
  if (s['kind'] == 'any') {
    return resource['kind'] != 'command' || rule['effect'] != 'allow';
  }
  if (s['kind'] != resource['kind']) return false;
  if (s['kind'] == 'path') {
    String path = resource['path'], pattern = s['path'];
    if (rule['effect'] == 'deny' && foldCase) {
      path = path.toLowerCase();
      pattern = pattern.toLowerCase();
    }
    return s['match'] == 'prefix' ? path.startsWith(pattern) : path == pattern;
  }
  if (s['kind'] != 'command') return false;
  // Old grants carry no proof of which confinement was approved.
  if (rule['effect'] == 'allow' &&
      (resource['overrides'] == true ||
          s['isolation'] == null ||
          s['isolation'] != resource['isolation'] ||
          s['sandboxMode'] != resource['sandboxMode'])) {
    return false;
  }
  String? canonical(dynamic value) =>
      foldCase ? (value as String?)?.toLowerCase() : value;
  if (canonical(s['resolved']) != canonical(resource['resolved']) ||
      s['cwd'] != resource['cwd'])
    return false;
  final prefix = s['argsPrefix'] as List, args = resource['argsPrefix'] as List;
  if (prefix.length > args.length) return false;
  for (var i = 0; i < prefix.length; i++)
    if (prefix[i] != args[i]) return false;
  return true;
}

Json evaluate(
  String tier,
  String role,
  String tool,
  String sideEffect,
  Json resource,
  List<Json> rules, {
  bool foldCase = false,
  int major = 1,
  Set<String> blocklist = defaultBlocklist,
}) {
  final hits = rules
      .where((r) => matches(r, resource, role, tool, foldCase, major))
      .toList();
  int rank(Json r) {
    final s = r['scope'];
    return s['kind'] == 'path'
        ? (s['match'] == 'exact' ? 1000000 : (s['path'] as String).length)
        : s['argsPrefix']?.length ?? 0;
  }

  hits.sort((a, b) {
    final order = rank(b).compareTo(rank(a));
    return order != 0
        ? order
        : (a['sequence'] ?? 0).compareTo(b['sequence'] ?? 0);
  });
  final deny = hits.where((r) => r['effect'] == 'deny').firstOrNull;
  final winner =
      deny ??
      hits.where((r) => r['grantId'] != null).firstOrNull ??
      hits.firstOrNull;
  final executable = (resource['executable'] as String? ?? '')
      .replaceAll('\\', '/')
      .split('/')
      .last
      .toLowerCase()
      .replaceFirst(RegExp(r'\.exe$'), '');
  final blocked =
      resource['blocked'] == true ||
      resource['kind'] == 'command' && blocklist.contains(executable);
  final shell = resource['kind'] == 'shell';
  final shellConsent =
      shell &&
      (resource['sandbox'] != true &&
              !(resource['unsandboxedByRequest'] == true && tier == 'yolo') ||
          resource['network'] == true ||
          resource['outsideWorkspace'] == true);
  final unverifiedWrite =
      tier == 'semi_auto' &&
      sideEffect == 'write' &&
      resource['sandbox'] != true;
  final verdict = blocked || deny != null
      ? 'deny'
      : shellConsent || unverifiedWrite && winner == null
      ? 'ask'
      : winner != null ||
            sideEffect == 'read' ||
            tier == 'yolo' ||
            tier == 'semi_auto' && (sideEffect == 'write' || shell)
      ? 'allow'
      : 'ask';
  return {
    'tier': tier,
    'verdict': verdict,
    'deciding': {
      'code': blocked
          ? 'blocklisted'
          : deny != null
          ? 'ruleDeny'
          : shellConsent
          ? resource['sandbox'] != true
                ? 'sandboxUnavailable'
                : 'shellElevation'
          : unverifiedWrite && winner == null
          ? 'sandboxUnavailable'
          : winner == null
          ? 'tierDefault'
          : winner.containsKey('grantId')
          ? 'sessionGrant'
          : 'ruleAllow',
      if (!blocked &&
          (!shellConsent || deny != null) &&
          winner?['ruleId'] != null)
        'ruleId': winner!['ruleId'],
      if (!blocked &&
          (!shellConsent || deny != null) &&
          winner?['grantId'] != null)
        'grantId': winner!['grantId'],
    },
    'matches': [
      for (final r in hits)
        {
          ...r,
          if (deny != null && r['effect'] == 'allow')
            'overriddenBy': deny['ruleId'],
        },
    ],
    'resource': resource,
  };
}

Json ruleScope(Json resource) => resource['kind'] == 'command'
    ? {
        for (final key in [
          'kind',
          'executable',
          'resolved',
          'cwd',
          'argsPrefix',
          'isolation',
          'sandboxMode',
        ])
          if (resource.containsKey(key)) key: resource[key],
      }
    : (Map.of(resource)..remove('sandbox'));
