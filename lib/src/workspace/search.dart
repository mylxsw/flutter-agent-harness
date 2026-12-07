import 'dart:convert';
import 'dart:io';

import 'package:glob/glob.dart';
import 'package:path/path.dart' as p;

import '../../runtime.dart';

const _excluded = {
  '.git',
  '.dart_tool',
  'build',
  'node_modules',
  'Pods',
  '.venv',
};
const _maxBytes = 4 * 1024 * 1024;

Glob? _includeGlob(String? pattern) {
  if (pattern == null) return null;
  try {
    return Glob(pattern, context: p.posix, caseSensitive: true);
  } on FormatException {
    throw ToolFailure('invalidGlob');
  } on ArgumentError {
    throw ToolFailure('invalidGlob');
  }
}

bool _included(Glob? pattern, String path) =>
    pattern == null ||
    pattern.matches(
      pattern.pattern.contains('/') ? path : p.posix.basename(path),
    );

class _Ignore {
  final String base;
  final Glob pattern;
  final bool anchored, directoryOnly, negate;
  _Ignore(
    this.base,
    this.pattern,
    this.anchored,
    this.directoryOnly,
    this.negate,
  );

  bool matches(String path, bool directory) {
    if (directoryOnly && !directory) return false;
    final local = base.isEmpty ? path : path.substring(base.length + 1);
    return pattern.matches(anchored ? local : p.posix.basename(local));
  }
}

Iterable<_Ignore> _ignores(Directory dir, String base) sync* {
  final file = File(p.join(dir.path, '.gitignore'));
  if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
      FileSystemEntityType.file)
    return;
  try {
    for (var line in file.readAsLinesSync()) {
      // Strip only unescaped trailing spaces.
      var end = line.length;
      while (end > 0 && line[end - 1] == ' ') {
        var slashes = 0;
        for (var i = end - 2; i >= 0 && line[i] == '\\'; i--) {
          slashes++;
        }
        if (slashes.isOdd) break;
        end--;
      }
      line = line.substring(0, end);
      if (line.isEmpty || line.startsWith('#')) continue;
      final negate = line.startsWith('!');
      if (negate) line = line.substring(1);
      final directoryOnly = line.endsWith('/');
      if (directoryOnly) line = line.substring(0, line.length - 1);
      final anchored = line.contains('/');
      if (line.startsWith('/')) line = line.substring(1);
      if (line.isEmpty) continue;
      // Braces are literal in gitignore, but Dart Glob supports alternatives.
      line = line.replaceAllMapped(
        RegExp(r'\\.|[{}]'),
        (m) => m[0]!.startsWith('\\') ? m[0]! : '\\' + m[0]!,
      );
      // Git treats a run of stars outside a full ** component as a single *.
      line = line
          .split('/')
          .map(
            (part) => part == '**'
                ? part
                : part.replaceAllMapped(
                    RegExp(r'\\.|[*]+'),
                    (m) => m[0]!.startsWith('\\') ? m[0]! : '*',
                  ),
          )
          .join('/');
      // Git's bracket negation uses ! and Dart Glob uses ^.
      line = line.replaceAllMapped(
        RegExp(r'\\.|\[!'),
        (m) => m[0] == '[!' ? '[^' : m[0]!,
      );
      try {
        yield _Ignore(
          base,
          _includeGlob(line)!,
          anchored,
          directoryOnly,
          negate,
        );
      } on ToolFailure {
        // An invalid pattern has no effect on other rules.
      }
    }
  } on FileSystemException {
    return;
  } on FormatException {
    return;
  }
}

bool _ignored(List<_Ignore> rules, String path, bool directory) {
  for (final rule in rules.reversed) {
    if (rule.matches(path, directory)) return !rule.negate;
  }
  return false;
}

Iterable<(String, File)> _files(String root, String scope) sync* {
  Iterable<(String, File)> visit(
    Directory dir,
    String base,
    List<_Ignore> inherited,
    List<String> remaining,
  ) sync* {
    final rules = [...inherited, ..._ignores(dir, base)];
    final Iterable<FileSystemEntity> entries;
    try {
      entries = remaining.isEmpty
          ? dir.listSync(followLinks: false)
          : [File(p.join(dir.path, remaining.first))];
    } on FileSystemException {
      return;
    }
    for (final entry in entries) {
      final name = p.basename(entry.path);
      if (_excluded.contains(name)) continue;
      final relative = base.isEmpty ? name : '$base/$name';
      final type = FileSystemEntity.typeSync(entry.path, followLinks: false);
      final directory = type == FileSystemEntityType.directory;
      if (_ignored(rules, relative, directory)) continue;
      if (directory) {
        yield* visit(
          Directory(entry.path),
          relative,
          rules,
          remaining.isEmpty ? remaining : remaining.sublist(1),
        );
      } else if (type == FileSystemEntityType.file && remaining.length <= 1) {
        yield (relative, File(entry.path));
      }
    }
  }

  yield* visit(Directory(root), '', [], scope == '.' ? [] : scope.split('/'));
}

List<Json> globFiles(String root, String scope, String? include) {
  final pattern = _includeGlob(include);
  final rows = <Json>[];
  for (final (path, file) in _files(root, scope)) {
    if (!_included(pattern, path)) continue;
    final stat = file.statSync();
    if (stat.type != FileSystemEntityType.file) continue;
    rows.add({
      'path': path,
      'modifiedAt': stat.modified.toUtc().toIso8601String(),
      'modifiedMicros': stat.modified.microsecondsSinceEpoch,
    });
  }
  return rows;
}

Json searchFiles(String root, String scope, Json args, String? executable) {
  final include = _includeGlob(args['include'] as String?);
  final query = args['query'] as String;
  final regex = args['regex'] == true;
  final caseSensitive = args['caseSensitive'] != false;
  final RegExp matcher;
  try {
    matcher = RegExp(
      regex ? query : RegExp.escape(query),
      unicode: true,
      caseSensitive: caseSensitive,
    );
  } on FormatException {
    throw ToolFailure('invalidRegex');
  }
  final fast = executable == null
      ? null
      : _ripgrep(root, scope, include, query, regex, caseSensitive, executable);
  if (fast != null) return fast;
  final matches = <Json>[], searched = <String>[], skipped = <String>[];
  for (final (path, file) in _files(root, scope)) {
    if (!_included(include, path)) continue;
    try {
      // Bound the read independently of the file length observed by stat.
      final handle = file.openSync();
      final List<int> bytes;
      try {
        final length = handle.lengthSync();
        if (length > _maxBytes) {
          skipped.add(path);
          continue;
        }
        bytes = handle.readSync(_maxBytes + 1);
      } finally {
        handle.closeSync();
      }
      if (bytes.length > _maxBytes || bytes.contains(0)) {
        skipped.add(path);
        continue;
      }
      final lines = RegExp(r'[^\n]*\n|[^\n]+$').allMatches(utf8.decode(bytes));
      searched.add(path);
      for (final (i, found) in lines.indexed) {
        final line = _stripTerminator(found[0]!);
        if (matcher.hasMatch(line)) matches.add(_match(path, i + 1, line));
      }
    } on FormatException {
      skipped.add(path);
    } on FileSystemException {
      skipped.add(path);
    }
  }
  return {'matches': matches, 'searched': searched, 'skipped': skipped};
}

String _stripTerminator(String line) =>
    line.replaceFirst(RegExp(r'\r?\n$'), '');

Json _match(String path, int number, String line) {
  final prefix = String.fromCharCodes(line.runes.take(500));
  return {
    'path': path,
    'line': number,
    'text': prefix,
    if (prefix != line) 'truncated': true,
  };
}

Json? _ripgrep(
  String root,
  String scope,
  Glob? include,
  String query,
  bool regex,
  bool caseSensitive,
  String executable,
) {
  // Walk from the workspace root so explicitly scoped files and directories
  // remain subject to the root's ignore rules.
  final outsideScope = <String>[];
  if (scope != '.') {
    var base = '';
    for (final part in scope.split('/')) {
      final dir = Directory(p.join(root, base));
      if (!dir.existsSync()) return null;
      for (final entry in dir.listSync(followLinks: false)) {
        final name = p.basename(entry.path);
        if (name != part) {
          final relative = base.isEmpty ? name : '$base/$name';
          final literal = relative.replaceAllMapped(
            RegExp(r'[\\*?{}\[\]]'),
            (match) => '\\' + match[0]!,
          );
          outsideScope.add('!/$literal');
        }
      }
      base = base.isEmpty ? part : '$base/$part';
    }
  }
  final ProcessResult result;
  try {
    result = Process.runSync(executable, [
      '--json',
      '--no-config',
      '--hidden',
      '--no-require-git',
      '--no-ignore-parent',
      '--no-ignore-global',
      '--max-filesize',
      '4M',
      '--crlf',
      '--encoding',
      'none',
      if (!regex) '--fixed-strings',
      if (!caseSensitive) '--ignore-case',
      for (final name in _excluded) ...['--glob', '!$name'],
      for (final path in outsideScope) ...['--glob', path],
      '--regexp',
      query,
      '--',
      '.',
    ], workingDirectory: root);
  } on ProcessException {
    return null;
  } on FormatException {
    return null;
  }
  if (result.exitCode != 0 && result.exitCode != 1) return null;
  final matches = <Json>[], searched = <String>{}, skipped = <String>{};
  for (final line in const LineSplitter().convert(result.stdout as String)) {
    final event = jsonDecode(line) as Json;
    final data = event['data'] as Json;
    final rawPath = data['path']?['text'];
    if (rawPath is! String) continue;
    final path = p.posix.normalize(
      Platform.isWindows ? rawPath.replaceAll('\\', '/') : rawPath,
    );
    if ((scope != '.' && path != scope && !p.posix.isWithin(scope, path)) ||
        !_included(include, path))
      continue;
    if (event['type'] == 'begin') searched.add(path);
    if (event['type'] == 'end' && data['binary_offset'] != null) {
      skipped.add(path);
    }
    if (event['type'] != 'match') continue;
    final text = data['lines']['text'];
    if (text is! String) {
      skipped.add(path);
      continue;
    }
    matches.add(
      _match(path, data['line_number'] as int, _stripTerminator(text)),
    );
  }
  return {
    'matches': matches.where((m) => !skipped.contains(m['path'])).toList(),
    'searched': searched.difference(skipped).toList(),
    'skipped': skipped.toList(),
  };
}
