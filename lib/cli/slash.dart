const slashUsage = {
  '/help': '/help',
  '/model': '/model [PROFILE|PROVIDER/MODEL]',
  '/provider': '/provider [NAME]',
  '/tier': '/tier [safe|semi_auto|yolo]',
  '/rules': '/rules [list | revoke ID]',
  '/sessions': '/sessions',
  '/new': '/new',
  '/resume': '/resume ID',
  '/status': '/status',
  '/config': '/config',
  '/compact': '/compact [now]',
  '/resolve': '/resolve CALL [--terminate]',
  '/exit': '/exit',
  '/quit': '/quit',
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
  words[0] = cmd;
  if (!slashUsage.containsKey(cmd)) {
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
    '/model' || '/provider' || '/tier' => words.length <= 2,
    '/compact' => words.length == 1 || words.length == 2 && words[1] == 'now',
    '/resume' => words.length == 2,
    '/resolve' =>
      words.length == 2 || words.length == 3 && words[2] == '--terminate',
    '/rules' =>
      words.length == 1 ||
          words.length == 2 && words[1] == 'list' ||
          words.length == 3 && words[1] == 'revoke',
    _ => words.length == 1,
  };
  if (!valid) throw FormatException('Usage: ${slashUsage[cmd]}');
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
