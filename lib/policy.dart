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
const permissionModes = ['default', 'acceptEdits', 'plan', 'bypassPermissions'];

String parsePermissionMode(String mode) {
  if (!permissionModes.contains(mode)) {
    throw FormatException(
      'Choose --permission-mode ${permissionModes.join(', ')}',
    );
  }
  return mode;
}

int permissionModeRank(String mode) => const [
  'plan',
  'default',
  'acceptEdits',
  'bypassPermissions',
].indexOf(parsePermissionMode(mode));

String modeVerdict(String mode, String effect, {required bool workspaceEdit}) {
  parsePermissionMode(mode);
  if (effect == 'read' || mode == 'bypassPermissions') return 'allow';
  if (mode == 'plan') return 'deny';
  return mode == 'acceptEdits' && workspaceEdit ? 'allow' : 'ask';
}

String policyEffect(String tool, String effect, String mode) =>
    mode == 'plan' &&
        const {
          'task_dispatch',
          'task_message',
          'task_cancel',
          'job_cancel',
        }.contains(tool)
    ? 'exec'
    : effect;

bool bounded(Json scope) {
  bool wild(String s) => s.contains('*') || s.contains('?');
  if (scope['kind'] == 'path')
    return !['.', './', '/', ''].contains(scope['path']) &&
        !wild(scope['path']);
  if (scope['kind'] == 'shell') {
    return scope['command'] is String &&
        (scope['command'] as String).trim().isNotEmpty;
  }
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
    return rule['effect'] == 'deny';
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
  if (s['kind'] == 'shell') {
    return s['command'] == resource['command'] &&
        s['cwd'] == resource['cwd'] &&
        (rule['effect'] == 'deny' ||
            (s['network'] == true) == (resource['network'] == true));
  }
  if (s['kind'] != 'command') return false;
  if (rule['effect'] == 'allow' && resource['overrides'] == true) return false;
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
  String permissionMode,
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
  final baseline = modeVerdict(
    permissionMode,
    sideEffect,
    workspaceEdit: sideEffect == 'write' && resource['kind'] == 'path',
  );
  final modeBlocks = baseline == 'deny';
  return {
    'permissionMode': permissionMode,
    'verdict': blocked || deny != null || modeBlocks
        ? 'deny'
        : winner != null
        ? 'allow'
        : baseline,
    'deciding': {
      'code': blocked
          ? 'blocklisted'
          : deny != null
          ? 'ruleDeny'
          : modeBlocks
          ? 'planMode'
          : winner == null
          ? 'modeDefault'
          : winner.containsKey('grantId')
          ? 'sessionGrant'
          : 'ruleAllow',
      if (!blocked && (!modeBlocks || deny != null)) ...{
        if (winner?['ruleId'] != null) 'ruleId': winner!['ruleId'],
        if (winner?['grantId'] != null) 'grantId': winner!['grantId'],
      },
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
        ])
          if (resource.containsKey(key)) key: resource[key],
      }
    : resource['kind'] == 'shell'
    ? {
        for (final key in ['kind', 'command', 'cwd', 'network'])
          key: resource[key],
      }
    : Map.of(resource);
