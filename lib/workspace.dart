import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'runtime.dart';
import 'src/workspace/search.dart';

Json fields(List<String> names, [List<String>? required]) => {
  'type': 'object',
  'properties': <String, Json>{
    for (final name in names) name: {'type': 'string'},
  },
  'required': required ?? names,
  'additionalProperties': false,
};

// The directory is optional for list_dir and search_text.
String observationPath(Json args) => switch (args['path']) {
  null || '' => '.',
  final String path => path,
  _ => throw ToolFailure('invalidArguments'),
};

class Workspace {
  final String root;
  final String? ripgrep;
  final String Function(String)? confine;
  final _observedVersions = <String, String>{};
  Workspace(Directory directory, {this.ripgrep = 'rg', this.confine})
    : root = directory.resolveSymbolicLinksSync();

  void restoreObservations(Iterable<Json> events) {
    for (final event in events) {
      if (event['type'] != 'toolFinished' ||
          event['name'] != 'read_file' ||
          event['localFile'] == false)
        continue;
      final result = event['result'];
      if (result is! Json ||
          result['version'] is! String ||
          result['path'] is! String)
        continue;
      try {
        _observedVersions[resolve(result['path'])] = result['version'];
      } on ArgumentError {
        // A previously observed path may now be a symbolic link.
      }
    }
  }

  String resolve(String path) {
    verifyWorkspaceRoot(root);
    if (path.isEmpty ||
        p.windows.rootPrefix(path).isNotEmpty ||
        path.contains('\\') ||
        path.split('/').contains('..') ||
        path.contains(':'))
      throw ArgumentError('Expected a workspace-relative path');
    var current = root;
    for (final part in p.posix.split(path)) {
      current = p.normalize(p.join(current, part));
      if (FileSystemEntity.typeSync(current, followLinks: false) ==
          FileSystemEntityType.link)
        throw ArgumentError('Symbolic links are unavailable');
    }
    return confine?.call(current) ?? current;
  }

  String relative(String path) =>
      p.split(p.relative(path, from: root)).join('/');
  String observe(String path) {
    final file = File(resolve(path));
    if (FileSystemEntity.typeSync(file.path, followLinks: false) ==
        FileSystemEntityType.notFound)
      return 'absent';
    final handle = file.openSync();
    try {
      late Digest digest;
      final hash = sha256.startChunkedConversion(
        ChunkedConversionSink<Digest>.withCallback(
          (values) => digest = values.single,
        ),
      );
      while (true) {
        final bytes = handle.readSync(64 * 1024);
        if (bytes.isEmpty) break;
        hash.add(bytes);
      }
      hash.close();
      return digest.toString();
    } finally {
      handle.closeSync();
    }
  }

  Json read(Json args) {
    final file = File(resolve(args['path']));
    final ranged = args.containsKey('startLine') || args.containsKey('endLine');
    if (!ranged && file.lengthSync() > 4 * 1024 * 1024)
      throw ToolFailure('fileTooLarge', {'totalBytes': file.lengthSync()});
    final bytes = file.readAsBytesSync();
    final content = utf8.decode(bytes);
    final result = <String, dynamic>{
      'path': args['path'],
      'content': content,
      'version': sha256.convert(bytes).toString(),
    };
    if (!ranged) {
      _observedVersions[file.path] = result['version'];
      return result;
    }
    final lines = RegExp(
      r'[^\n]*\n|[^\n]+$',
    ).allMatches(content).map((m) => m[0]!).toList();
    final start = args['startLine'] ?? 1,
        end = args['endLine'] ?? math.max(1, lines.length);
    if (start is! int ||
        end is! int ||
        start < 1 ||
        end < start ||
        start > math.max(1, lines.length))
      throw ToolFailure('invalidRange');
    final last = math.min(end, lines.length);
    final rangedContent = lines.sublist(start - 1, last).join();
    _observedVersions[file.path] = result['version'];
    return {
      ...result,
      'content': rangedContent,
      'startLine': start,
      'endLine': last,
      'totalLines': lines.length,
      'hasMore': last < lines.length,
    };
  }

  Json page(
    String tool,
    String field,
    Json args,
    List<dynamic> rows,
    int fallback,
  ) {
    final shape = tool == 'list_dir'
        ? '${observationPath(args)}\u0000'
        : jsonEncode([
            observationPath(args),
            args['query'],
            args['regex'] == true,
            args['caseSensitive'] != false,
            args['include'],
            args['orderBy'] ?? 'path',
          ]);
    final hash = sha256.convert(utf8.encode(shape)).toString();
    final limit = args['limit'] ?? fallback;
    if (limit is! int || limit < 1 || limit > 1000)
      throw ToolFailure('invalidLimit');
    final byTime = tool == 'glob_files' && args['orderBy'] == 'modified';
    Object key(dynamic row) => switch (field) {
      'entries' => row,
      'files' => byTime ? [row['path'], row['modifiedMicros']] : row['path'],
      _ => [row['path'], row['line']],
    };
    int compare(dynamic a, dynamic b) {
      if (a is String) return a.compareTo(b as String);
      final path = (a[0] as String).compareTo(b[0] as String);
      final number = (a[1] as int).compareTo(b[1] as int);
      return byTime
          ? (number == 0 ? path : -number)
          : (path == 0 ? number : path);
    }

    rows.sort((a, b) => compare(key(a), key(b)));
    var start = 0;
    if (args.containsKey('cursor') && args['cursor'] != '') {
      try {
        final cursor = jsonDecode(
          utf8.decode(base64Url.decode(args['cursor'])),
        );
        if (cursor.length != 3 || cursor[0] != tool || cursor[1] != hash)
          throw FormatException();
        final last = cursor[2];
        if (field == 'entries' || (field == 'files' && !byTime)
            ? last is! String
            : last is! List ||
                  last.length != 2 ||
                  last[0] is! String ||
                  last[1] is! int)
          throw FormatException();
        start = rows.takeWhile((row) => compare(key(row), last) <= 0).length;
      } catch (_) {
        throw ToolFailure('invalidCursor');
      }
    }
    final items = rows.skip(start).take(limit).toList();
    final more = start + items.length < rows.length;
    return {
      field: items,
      'total': rows.length,
      'hasMore': more,
      if (more)
        'nextCursor': base64Url.encode(
          utf8.encode(jsonEncode([tool, hash, key(items.last)])),
        ),
    };
  }

  String _scope(Json args) {
    final target = resolve(observationPath(args));
    if (FileSystemEntity.typeSync(target) == FileSystemEntityType.notFound) {
      throw ToolFailure('pathNotFound');
    }
    return relative(target);
  }

  Json search(Json args) {
    final scope = _scope(args);
    final result = searchFiles(root, scope, args, ripgrep);
    return _searchPage({...args, 'path': scope}, result);
  }

  Json _searchPage(Json args, Json result) => {
    'searched': (result['searched'] as List<String>)..sort(),
    ...page('search_text', 'matches', args, result['matches'], 200),
    'skipped': (result['skipped'] as List<String>)..sort(),
  };

  Json _globPage(Json args, List<Json> rows) {
    final result = page('glob_files', 'files', args, rows, 200);
    for (final row in result['files']) {
      row.remove('modifiedMicros');
    }
    return result;
  }

  String _observedVersion(Json args) {
    final expected = args['expectedVersion'];
    if (expected is String) return expected;
    if (args.containsKey('expectedVersion'))
      throw ToolFailure('invalidArguments');
    final path = resolve(args['path']);
    return _observedVersions[path] ??
        (throw ToolFailure('readFileFirst', {'path': relative(path)}));
  }

  Tool delete() {
    void validate(Json args) {
      final expected = _observedVersion(args);
      final actual = observe(args['path']);
      if (actual == 'absent' || actual != expected) throw Conflict();
    }

    return Tool(
      (args) {
        validate(args);
        File(resolve(args['path'])).deleteSync();
        return {'status': 'ok', 'version': 'absent'};
      },
      workspaceRoot: root,
      meta: const ToolMeta(
        'delete_file',
        '1.0.0',
        SideEffect.write,
        resourceKind: 'path',
      ),
      validate: validate,
      resolveExpectedVersion: _observedVersion,
      diff: (args) {
        validate(args);
        final path = relative(resolve(args['path']));
        final size = File(resolve(path)).lengthSync();
        return '--- a/$path\n+++ /dev/null\nDelete $size bytes';
      },
      proposedVersion: (_) => 'absent',
      schema: schema(
        'Delete a file after read_file or with its expected version',
        ['path', 'expectedVersion'],
        ['path'],
      ),
    );
  }

  Tool mutation(bool create) {
    bool creating(Json args) => create && !args.containsKey('expectedVersion');
    void validate(Json args) {
      final expected = create
          ? args['expectedVersion']
          : _observedVersion(args);
      final actual = observe(args['path']);
      if (creating(args)
          ? actual != 'absent'
          : actual == 'absent' || actual != expected)
        throw Conflict();
    }

    (String, int?) replacement(Json args) {
      validate(args);
      final content = args['content'];
      if (args.containsKey('content') && content is! String)
        throw ToolFailure('invalidArguments');
      if (content is String &&
          !args.containsKey('oldText') &&
          !args.containsKey('newText'))
        return (content, null);
      final old = args['oldText'], updated = args['newText'];
      if (create || old is! String || old.isEmpty || updated is! String)
        throw ToolFailure('invalidArguments');
      if (old == updated) throw ToolFailure('noChange');
      final original = File(resolve(args['path'])).readAsStringSync();
      // An unqualified edit needs a unique starting position. Preserve
      // replaceAll's non-overlapping exact replacements when explicitly asked.
      final exact = args['replaceAll'] == true
          ? old.allMatches(original).length
          : _matchStarts(original, old).length;
      final fuzzy = exact == 0
          ? _whitespaceMatches(original, old)
          : <(int, int)>[];
      final count = exact == 0 ? fuzzy.length : exact;
      if (count == 0 ||
          count > 1 && (exact == 0 || args['replaceAll'] != true)) {
        throw ToolFailure(count == 0 ? 'noMatch' : 'ambiguousMatch', {
          if (count > 1) 'count': count,
          'nearby': _nearby(original, old, fuzzy),
        });
      }
      final result = exact != 0
          ? original.replaceAll(old, updated)
          : original.replaceRange(fuzzy.single.$1, fuzzy.single.$2, updated);
      if (result == original) throw ToolFailure('noChange');
      // Some gateways fill unused optional fields. Never grant a mixed call
      // if its nonempty full-file proposal differs from the targeted result.
      if (content is String && content.isNotEmpty && content != result)
        throw ToolFailure('invalidArguments');
      return (result, count);
    }

    return Tool(
      (args) {
        final (content, count) = replacement(args);
        final file = File(resolve(args['path']));
        final bytes = utf8.encode(content);
        if (creating(args)) {
          try {
            file.createSync(exclusive: true);
          } on FileSystemException {
            if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
                FileSystemEntityType.notFound)
              throw Conflict();
            rethrow;
          }
          file.writeAsBytesSync(bytes, flush: true);
        } else {
          final temp = File(p.join(file.parent.path, '.harness-${newId()}'));
          temp.createSync(exclusive: true);
          try {
            temp.writeAsBytesSync(bytes, flush: true);
            validate(args);
            temp.renameSync(file.path);
          } finally {
            if (temp.existsSync()) temp.deleteSync();
          }
        }
        return {
          'status': 'ok',
          'version': sha256.convert(bytes).toString(),
          if (count != null) 'replacements': count,
        };
      },
      workspaceRoot: root,
      meta: ToolMeta(
        create ? 'write_file' : 'edit_file',
        '1.1.0',
        SideEffect.write,
        resourceKind: 'path',
      ),
      validate: validate,
      resolveExpectedVersion: create ? null : _observedVersion,
      diff: (args) {
        validate(args);
        final oldContent = creating(args)
            ? ''
            : File(resolve(args['path'])).readAsStringSync();
        final newContent = replacement(args).$1;
        if (args.containsKey('oldText'))
          return _targetedDiff(args['path'], oldContent, newContent);
        final old = const LineSplitter().convert(oldContent);
        final lines = const LineSplitter().convert(newContent);
        const missingNewline = r'\ No newline at end of file';
        final path = args['path'];
        return [
          creating(args) ? '--- /dev/null' : '--- a/$path',
          '+++ b/$path',
          '@@ -${old.isEmpty ? 0 : 1},${old.length} +${lines.isEmpty ? 0 : 1},${lines.length} @@',
          ...old.map((s) => '-$s'),
          if (oldContent.isNotEmpty && !oldContent.endsWith('\n'))
            missingNewline,
          ...lines.map((s) => '+$s'),
          if (newContent.isNotEmpty && !newContent.endsWith('\n'))
            missingNewline,
        ].join('\n');
      },
      proposedVersion: (args) =>
          sha256.convert(utf8.encode(replacement(args).$1)).toString(),
      modelSchema: create
          ? null
          : schema(
              'Replace oldText with newText after read_file. Omit content and reuse the observed version or supply expectedVersion. Use write_file with expectedVersion for a whole-file replacement.',
              ['path', 'expectedVersion', 'oldText', 'newText', 'replaceAll'],
              ['path', 'oldText', 'newText'],
            ),
      schema: schema(
        create ? 'Create or replace a versioned file' : 'Edit a versioned file',
        [
          'path',
          'content',
          'expectedVersion',
          if (!create) ...['oldText', 'newText', 'replaceAll'],
        ],
        ['path', if (create) 'content'],
      ),
    );
  }

  bool _visible(String path) {
    try {
      confine?.call(path);
      return true;
    } on ToolFailure {
      return false;
    }
  }

  Map<String, Tool> tools({bool writable = false}) => {
    if (writable) 'write_file': mutation(true),
    if (writable) 'edit_file': mutation(false),
    if (writable) 'delete_file': delete(),
    'list_dir': Tool(
      (args) => page(
        'list_dir',
        'entries',
        args,
        Directory(resolve(observationPath(args)))
            .listSync(followLinks: false)
            .where((e) => _visible(e.path))
            .map((e) => relative(e.path))
            .toList(),
        500,
      ),
      workspaceRoot: root,
      meta: const ToolMeta(
        'list_dir',
        '1.1.0',
        SideEffect.read,
        idempotent: true,
        resourceKind: 'path',
      ),
      schema: schema('List directory entries', ['path', 'limit', 'cursor'], []),
    ),
    'search_text': Tool(
      search,
      start: (args, _) async {
        final scope = _scope(args), root = this.root, executable = ripgrep;
        final result = await Isolate.run(
          () => searchFiles(root, scope, args, executable),
        );
        verifyWorkspaceRoot(root);
        return _searchPage({...args, 'path': scope}, result);
      },
      workspaceRoot: root,
      meta: const ToolMeta(
        'search_text',
        '1.1.0',
        SideEffect.read,
        idempotent: true,
        resourceKind: 'path',
      ),
      schema: schema(
        'Search workspace text. Literal and case-sensitive by default. Regex uses Dart Unicode syntax. Include can be a file glob.',
        [
          'path',
          'query',
          'regex',
          'include',
          'caseSensitive',
          'limit',
          'cursor',
        ],
        ['query'],
      ),
    ),
    'glob_files': Tool(
      (args) {
        final scope = _scope(args);
        return _globPage({
          ...args,
          'path': scope,
        }, globFiles(root, scope, args['include']));
      },
      start: (args, _) async {
        final scope = _scope(args),
            root = this.root,
            include = args['include'] as String?;
        final rows = await Isolate.run(() => globFiles(root, scope, include));
        verifyWorkspaceRoot(root);
        return _globPage({...args, 'path': scope}, rows);
      },
      workspaceRoot: root,
      meta: const ToolMeta(
        'glob_files',
        '1.0.0',
        SideEffect.read,
        idempotent: true,
        resourceKind: 'path',
      ),
      schema: schema(
        'Find workspace files matching an include glob. Order by path or newest modification time.',
        ['path', 'include', 'orderBy', 'limit', 'cursor'],
        [],
      ),
    ),
    'read_file': Tool(
      read,
      workspaceRoot: root,
      meta: const ToolMeta(
        'read_file',
        '1.1.0',
        SideEffect.read,
        idempotent: true,
        resourceKind: 'path',
      ),
      schema: schema(
        'Read file lines',
        ['path', 'startLine', 'endLine'],
        ['path'],
      ),
    ),
  };
  Json schema(String description, List<String> names, List<String> required) {
    final result = fields(names, required);
    result['description'] = description;
    for (final n in names) {
      if (['endLine', 'startLine', 'limit'].contains(n))
        result['properties'][n] = {
          'type': 'integer',
          'minimum': 1,
          if (n == 'limit') 'maximum': 1000,
        };
      if (n == 'path' && !required.contains('path')) {
        result['properties'][n]['description'] =
            'Workspace-relative path. Omit or use "." for the workspace root.';
      }
      if (n == 'oldText') {
        result['properties'][n]['description'] =
            'Copy the exact substring to replace from read_file, including any '
            'whitespace inside the match. Use a unique match unless replaceAll is true.';
      }
      if (n == 'newText') {
        result['properties'][n]['description'] =
            'Replace only the matched substring. All surrounding text stays in place. '
            'For example, to change "Item: red" to "Item: blue" with oldText "red", '
            'set newText to "blue". Use an empty string to delete the match.';
      }
      if (n == 'cursor')
        result['properties'][n]['description'] =
            'Omit on the first page. For subsequent pages use the returned nextCursor.';
      if (['replaceAll', 'regex', 'caseSensitive'].contains(n)) {
        result['properties'][n] = {'type': 'boolean'};
      }
      if (n == 'orderBy')
        result['properties'][n]['enum'] = ['path', 'modified'];
    }
    return result;
  }
}

Iterable<int> _matchStarts(String text, String needle) sync* {
  for (
    var index = text.indexOf(needle);
    index != -1;
    index = text.indexOf(needle, index + 1)
  ) {
    yield index;
  }
}

// Store offsets only for whitespace removed during normalization.
List<(int, int)> _whitespaceMatches(String original, String old) {
  final trailing = RegExp(r'(?<![ \t])[ \t]+(?=\r?\n|$)');
  final needle = old.replaceAll(trailing, '');
  if (needle.isEmpty) return [];
  final gaps = <(int, int)>[];
  var removed = 0;
  for (final match in trailing.allMatches(original)) {
    removed += match.end - match.start;
    gaps.add((match.end - removed, removed));
  }
  int offset(int position, {required bool end}) {
    var low = 0, high = gaps.length;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      final gap = gaps[mid].$1;
      if (gap < position || (!end && gap == position)) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    return position + (low == 0 ? 0 : gaps[low - 1].$2);
  }

  final normalized = original.replaceAll(trailing, '');
  final needsLineEnd =
      old.length != old.trimRight().length &&
      (old.endsWith(' ') || old.endsWith('\t'));
  final matches = <(int, int)>[];
  for (final start in _matchStarts(normalized, needle)) {
    final end = start + needle.length;
    if (needsLineEnd &&
        end != normalized.length &&
        !normalized.startsWith('\n', end) &&
        !normalized.startsWith('\r\n', end))
      continue;
    matches.add((offset(start, end: false), offset(end, end: !needsLineEnd)));
    if (matches.length == 2) break;
  }
  return matches;
}

List<Json> _nearby(String original, String old, List<(int, int)> fuzzy) {
  final lines = const LineSplitter().convert(original);
  final anchor = const LineSplitter()
      .convert(old)
      .map((line) => line.trim())
      .firstWhere((line) => line.isNotEmpty, orElse: () => '');
  Iterable<int> matchingLines() sync* {
    if (anchor.isEmpty) return;
    final firstWord = anchor.split(RegExp(r'\s+')).first;
    for (final (i, line) in lines.indexed) {
      if (line.contains(anchor) || line.trimLeft().startsWith(firstWord))
        yield i;
    }
  }

  final anchors = fuzzy.isNotEmpty
      ? [
          for (final match in fuzzy.take(3))
            '\n'.allMatches(original.substring(0, match.$1)).length,
        ]
      : matchingLines().take(3).toList();
  final indices = <int>{};
  for (final i in anchors.isEmpty ? [0] : anchors) {
    for (var j = math.max(0, i - 1); j < math.min(i + 2, lines.length); j++) {
      indices.add(j);
    }
  }
  return [
    for (final i in indices)
      {'line': i + 1, 'text': String.fromCharCodes(lines[i].runes.take(200))},
  ];
}

String _targetedDiff(String path, String before, String after) {
  List<String> lines(String text) =>
      RegExp(r'[^\n]*\n|[^\n]+$').allMatches(text).map((m) => m[0]!).toList();
  final old = lines(before), updated = lines(after);
  var first = 0, suffix = 0;
  while (first < old.length &&
      first < updated.length &&
      old[first] == updated[first])
    first++;
  while (suffix < old.length - first &&
      suffix < updated.length - first &&
      old[old.length - 1 - suffix] == updated[updated.length - 1 - suffix])
    suffix++;
  final start = math.max(0, first - 3), context = math.min(3, suffix);
  final oldEnd = old.length - suffix, newEnd = updated.length - suffix;
  final parts = [
    '--- a/$path',
    '+++ b/$path',
    '@@ -${old.isEmpty ? 0 : start + 1},${oldEnd + context - start} +${updated.isEmpty ? 0 : start + 1},${newEnd + context - start} @@',
  ];
  void append(String marker, Iterable<String> block) {
    for (final line in block) {
      parts.add(
        marker +
            (line.endsWith('\n') ? line.substring(0, line.length - 1) : line),
      );
      if (!line.endsWith('\n')) parts.add(r'\ No newline at end of file');
    }
  }

  append(' ', old.sublist(start, first));
  append('-', old.sublist(first, oldEnd));
  append('+', updated.sublist(first, newEnd));
  append(' ', updated.sublist(newEnd, newEnd + context));
  return parts.join('\n');
}
