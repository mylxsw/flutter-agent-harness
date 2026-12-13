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

// Git wildmatch defines POSIX classes over ASCII, regardless of the locale.
// Escape a leading literal ! so Glob does not parse it as class negation.
const _posixRanges = {
  'alnum': '0-9A-Za-z',
  'alpha': 'A-Za-z',
  'blank': ' \t',
  'cntrl': '\x00-\x1f\x7f',
  'digit': '0-9',
  'graph': r'\!-~',
  'lower': 'a-z',
  'print': ' -~',
  'punct': r'\!-.:-@\[-`{-~',
  'space': ' \t-\r',
  'upper': 'A-Z',
  'xdigit': '0-9A-Fa-f',
};

String _expandPosixClasses(String pattern) {
  var inRange = false;
  return pattern.replaceAllMapped(RegExp(r'\\.|\[:([a-z]+):\]|[\[\]]'), (
    match,
  ) {
    final token = match[0]!;
    if (token == '[') inRange = true;
    if (token == ']') inRange = false;
    final name = match[1];
    return inRange && name != null
        ? _posixRanges[name] ??
              (throw const FormatException('Unknown POSIX class'))
        : token;
  });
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
          _includeGlob(_expandPosixClasses(line))!,
          anchored,
          directoryOnly,
          negate,
        );
      } on ToolFailure {
        continue;
      } on FormatException {
        // An invalid pattern has no effect on other rules.
        continue;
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

// The root is canonical at admission. Recheck at the access boundary,
// including searches that start later in a worker isolate.
void verifyWorkspaceRoot(String root) {
  try {
    if (Directory(root).resolveSymbolicLinksSync() == root) return;
  } on FileSystemException {
    // A missing or inaccessible root is no longer the admitted workspace.
  }
  throw ToolFailure('workspaceChanged');
}

Iterable<(String, File)> _files(String root, String scope) sync* {
  verifyWorkspaceRoot(root);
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
  final files = [
    for (final (path, file) in _files(root, scope))
      if (_included(include, path)) (path, file),
  ];
  // Dart owns the public regex and case-folding semantics. ripgrep can find
  // candidates for single-line, case-sensitive literals without dialect drift.
  final canPrefilter =
      !regex &&
      caseSensitive &&
      query.isNotEmpty &&
      !query.contains(RegExp(r'[\x00\r\n]'));
  final candidates = executable != null && canPrefilter
      ? _ripgrepCandidates(
          root,
          [
            for (final (path, file) in files)
              if (file.statSync().size <= _maxBytes) path,
          ],
          query,
          executable,
        )
      : null;
  verifyWorkspaceRoot(root);
  final matches = <Json>[], searched = <String>[], skipped = <String>[];
  for (final (path, file) in files) {
    try {
      // Enumeration and the external prefilter can be separated from this
      // read by an arbitrary delay. Reject redirected parents and leaves.
      if (file.resolveSymbolicLinksSync() != file.path)
        throw ToolFailure('workspaceChanged');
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
      final text = utf8.decode(bytes);
      searched.add(path);
      // Confirm non-candidates against the decoded snapshot too. A file could
      // have changed between ripgrep's read and this read.
      if (canPrefilter &&
          !(candidates?.contains(path) ?? false) &&
          !text.contains(query))
        continue;
      for (final (i, line) in const LineSplitter().convert(text).indexed) {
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

Json _match(String path, int number, String line) {
  final prefix = String.fromCharCodes(line.runes.take(500));
  return {
    'path': path,
    'line': number,
    'text': prefix,
    if (prefix != line) 'truncated': true,
  };
}

Set<String>? _ripgrepCandidates(
  String root,
  List<String> paths,
  String query,
  String executable,
) {
  final candidates = <String>{};
  // Pass explicit, already-filtered files so ripgrep cannot apply a different
  // ignore dialect or visit an ignored directory. Bound the argument list.
  const batchSize = 128;
  try {
    for (var start = 0; start < paths.length; start += batchSize) {
      verifyWorkspaceRoot(root);
      final batch = paths.skip(start).take(batchSize);
      for (final path in batch) {
        final file = File(p.join(root, path));
        if (file.resolveSymbolicLinksSync() != file.path)
          throw ToolFailure('workspaceChanged');
      }
      final result = Process.runSync(executable, [
        '--json',
        '--no-config',
        '--fixed-strings',
        '--max-count',
        '1',
        '--encoding',
        'none',
        '--regexp',
        query,
        '--',
        for (final path in batch) './$path',
      ], workingDirectory: root);
      if (result.exitCode != 0 && result.exitCode != 1) return null;
      for (final line in const LineSplitter().convert(
        result.stdout as String,
      )) {
        final event = jsonDecode(line) as Json;
        if (event['type'] != 'match') continue;
        final path = event['data']['path']['text'];
        if (path is String) {
          candidates.add(
            p.posix.normalize(
              Platform.isWindows ? path.replaceAll('\\', '/') : path,
            ),
          );
        }
      }
    }
    return candidates;
  } on FileSystemException {
    return null;
  } on ProcessException {
    return null;
  } on FormatException {
    return null;
  }
}
