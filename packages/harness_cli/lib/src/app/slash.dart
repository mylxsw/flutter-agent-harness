import 'l10n.dart';

const slashUsage = {
  '/model': '/model [MODEL|ALIAS]',
  '/connect': '/connect [NAME]',
  '/permissions': '/permissions [MODE]',
  '/sandbox': '/sandbox',
  '/skills': '/skills',
  '/mcp': '/mcp [COMMAND ...]',
  '/memory': '/memory [show | refresh]',
  '/new': '/new',
  '/resume': '/resume [ID]',
  '/branch': '/branch',
  '/compact': '/compact [inspect | now]',
  '/rules': '/rules [list | revoke ID]',
  '/status': '/status',
  '/usage': '/usage',
  '/help': '/help',
  '/config': '/config',
  '/provider': '/provider [NAME]',
  '/tasks': '/tasks',
  '/team': '/team',
  '/sessions': '/sessions',
  '/resolve': '/resolve CALL [--terminate]',
  // Member and expert commands follow the everyday ones, so the palette's
  // first page and prefix completion keep offering those first.
  '/agents': '/agents [NAME]',
  '/agent': '/agent',
  '/return': '/return',
  '/resume-expert': '/resume-expert',
  '/resolve-expert': '/resolve-expert [CALL RECEIPT]',
  '/archive': '/archive',
  '/exit': '/exit',
  '/quit': '/quit',
};

/// One-line descriptions for the command palette.
String slashHelp(String command, Lang l) => switch (command) {
  '/agents' => 'Choose a named agent',
  '/agent' => 'Show the active member and capabilities',
  '/return' => 'Return the conversation to its primary owner',
  '/resume-expert' => 'Resume a paused expert turn',
  '/resolve-expert' => 'Record an independently verified expert outcome',
  '/archive' => 'Archive the active agent session',
  '/model' => l('Switch model', '切换模型'),
  '/connect' => l('Add a connection or replace its API key', '添加连接或更换 API 密钥'),
  '/permissions' => l('Choose a permission mode', '选择权限模式'),
  '/sandbox' => l('Toggle the OS sandbox for this session', '切换当前会话的系统沙箱'),
  '/mcp' => l('Manage MCP servers', '管理 MCP 服务'),
  '/skills' => l('List available skills', '查看可用 Skills'),
  '/memory' => l('Edit or refresh project memory', '编辑或刷新项目记忆'),
  '/new' => l('New session', '新会话'),
  '/resume' => l('Open a past session', '打开历史会话'),
  '/branch' => l('Branch from a past message', '从历史消息创建分支'),
  '/compact' => l('Compact context', '压缩上下文'),
  '/rules' => l('Saved permissions', '已保存的授权'),
  '/status' => l('Usage and session info', '用量与会话信息'),
  '/usage' => l('Token usage for this session', '查看本次会话的 token 用量'),
  '/help' => l('Commands and keys', '命令与快捷键'),
  '/config' => l('Effective configuration', '当前配置'),
  '/provider' => l('Open /model at a connection', '打开 /model 并定位到连接'),
  '/team' => 'Shared work and accepted results',
  '/tasks' => l('Live tasks and results', '实时任务与结果'),
  '/sessions' => l('Sessions in this directory', '本目录的会话'),
  '/resolve' => l('Reconcile an interrupted effect', '处理中断的操作'),
  '/exit' || '/quit' => l('Leave harness', '退出'),
  _ => '',
};

List<String> parseSlash(String input) {
  final words = <String>[];
  final tokens = RegExp(r'\s*(?:"((?:\\"|[^"])*)"|([^"\s]+))(?=\s|$)');
  final text = input.trim();
  var offset = 0;
  while (offset < text.length) {
    final m = tokens.matchAsPrefix(text, offset);
    if (m == null) throw const FormatException('Invalid quoted argument.');
    words.add(m[1]?.replaceAll(r'\"', '"') ?? m[2]!);
    offset = m.end;
  }
  final cmd = words.first.toLowerCase();
  final usage = slashUsage[cmd];
  words[0] = cmd;
  if (usage == null) {
    final close =
        slashUsage.keys
            .map((k) => (k, distance(cmd, k)))
            .where((p) => p.$2 <= 2)
            .toList()
          ..sort((a, b) => a.$2.compareTo(b.$2));
    throw FormatException(
      'Unknown command $cmd. ${close.isEmpty ? '' : 'Did you mean ${close.first.$1}? '}Type /help for all commands.',
    );
  }
  final valid = switch (cmd) {
    '/agents' ||
    '/model' ||
    '/provider' ||
    '/connect' ||
    '/permissions' => words.length <= 2,
    '/memory' =>
      words.length == 1 ||
          words.length == 2 &&
              const {'show', 'refresh', 'reload'}.contains(words[1]),
    '/mcp' => true,
    '/compact' =>
      words.length == 1 ||
          words.length == 2 && const {'inspect', 'now'}.contains(words[1]),
    '/resume' => words.length <= 2,
    '/resolve-expert' => words.length == 1 || words.length == 3,
    '/resolve' =>
      words.length == 2 || words.length == 3 && words[2] == '--terminate',
    '/rules' =>
      words.length == 1 ||
          words.length == 2 && words[1] == 'list' ||
          words.length == 3 && words[1] == 'revoke',
    _ => words.length == 1,
  };
  if (!valid) throw FormatException('Usage: $usage');
  return words;
}

int distance(String a, String b) {
  var prev = List.generate(b.length + 1, (i) => i);
  for (var i = 0; i < a.length; i++) {
    final row = [i + 1];
    for (var j = 0; j < b.length; j++) {
      final insert = row[j] + 1,
          delete = prev[j + 1] + 1,
          sub = prev[j] + (a[i] == b[j] ? 0 : 1);
      final min = insert < delete ? insert : delete;
      row.add(sub < min ? sub : min);
    }
    prev = row;
  }
  return prev.last;
}
