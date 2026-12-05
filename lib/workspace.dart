import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'runtime.dart';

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
  Workspace(Directory directory) : root = directory.resolveSymbolicLinksSync();
  String resolve(String path) {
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
    return current;
  }

  String relative(String path) =>
      p.split(p.relative(path, from: root)).join('/');
  String observe(String path) {
    final file = File(resolve(path));
    if (FileSystemEntity.typeSync(file.path) == FileSystemEntityType.notFound)
      return 'absent';
    return sha256.convert(file.readAsBytesSync()).toString();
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
    if (!ranged) return result;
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
    return {
      ...result,
      'content': lines.sublist(start - 1, last).join(),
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
    final hash = sha256
        .convert(
          utf8.encode('${observationPath(args)}\u0000${args['query'] ?? ''}'),
        )
        .toString();
    final limit = args['limit'] ?? fallback;
    if (limit is! int || limit < 1 || limit > 1000)
      throw ToolFailure('invalidLimit');
    Object key(dynamic row) =>
        field == 'entries' ? row : [row['path'], row['line']];
    var start = 0;
    if (args.containsKey('cursor') && args['cursor'] != '') {
      try {
        final cursor = jsonDecode(
          utf8.decode(base64Url.decode(args['cursor'])),
        );
        if (cursor.length != 3 || cursor[0] != tool || cursor[1] != hash)
          throw FormatException();
        final last = cursor[2];
        if (field == 'entries'
            ? last is! String
            : last is! List ||
                  last.length != 2 ||
                  last[0] is! String ||
                  last[1] is! int)
          throw FormatException();
        start = rows.takeWhile((row) {
          if (row is String) return row.compareTo(last) <= 0;
          final d = (row['path'] as String).compareTo(last[0]);
          return d < 0 || (d == 0 && row['line'] <= last[1]);
        }).length;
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

  Json search(Json args) {
    final matches = <Json>[], searched = <String>[], skipped = <String>[];
    final target = resolve(observationPath(args));
    final entities = File(target).existsSync()
        ? [File(target)]
        : (Directory(target).listSync(recursive: true, followLinks: false)
            ..sort((a, b) => relative(a.path).compareTo(relative(b.path))));
    for (final entity in entities.whereType<File>()) {
      final path = relative(entity.path);
      try {
        final lines = const LineSplitter().convert(
          File(resolve(path)).readAsStringSync(),
        );
        searched.add(path);
        for (var i = 0; i < lines.length; i++) {
          if (lines[i].contains(args['query'] as String))
            matches.add({
              'path': path,
              'line': i + 1,
              'text': lines[i].substring(0, math.min(500, lines[i].length)),
              if (lines[i].length > 500) 'truncated': true,
            });
        }
      } on FormatException {
        skipped.add(path);
      }
    }
    return {
      'searched': searched,
      ...page('search_text', 'matches', args, matches, 200),
      'skipped': skipped,
    };
  }

  Tool mutation(bool create) {
    bool creating(Json args) => create && !args.containsKey('expectedVersion');
    void validate(Json args) {
      if (!create && args['expectedVersion'] is! String)
        throw ToolFailure('invalidArguments');
      final actual = observe(args['path']);
      if (creating(args)
          ? actual != 'absent'
          : actual == 'absent' || actual != args['expectedVersion'])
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
      final count = old.allMatches(original).length;
      if (count == 0) throw ToolFailure('noMatch');
      if (count > 1 && args['replaceAll'] != true)
        throw ToolFailure('ambiguousMatch', {'count': count});
      final result = original.replaceAll(old, updated);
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
      meta: ToolMeta(
        create ? 'write_file' : 'edit_file',
        '1.1.0',
        SideEffect.write,
        resourceKind: 'path',
      ),
      validate: validate,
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
              'Replace exact oldText with newText using the version from read_file; omit content. Use write_file with expectedVersion for a whole-file replacement.',
              ['path', 'expectedVersion', 'oldText', 'newText', 'replaceAll'],
              ['path', 'expectedVersion', 'oldText', 'newText'],
            ),
      schema: schema(
        create ? 'Create or replace a versioned file' : 'Edit a versioned file',
        [
          'path',
          'content',
          'expectedVersion',
          if (!create) ...['oldText', 'newText', 'replaceAll'],
        ],
        ['path', if (create) 'content' else 'expectedVersion'],
      ),
    );
  }

  Map<String, Tool> tools({bool writable = false}) => {
    if (writable) 'write_file': mutation(true),
    if (writable) 'edit_file': mutation(false),
    'list_dir': Tool(
      (args) => page(
        'list_dir',
        'entries',
        args,
        Directory(
            resolve(observationPath(args)),
          ).listSync(followLinks: false).map((e) => relative(e.path)).toList()
          ..sort(),
        500,
      ),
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
      meta: const ToolMeta(
        'search_text',
        '1.1.0',
        SideEffect.read,
        idempotent: true,
        resourceKind: 'path',
      ),
      schema: schema(
        'Find literal text',
        ['path', 'query', 'limit', 'cursor'],
        ['query'],
      ),
    ),
    'read_file': Tool(
      read,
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
      if (n == 'replaceAll') result['properties'][n] = {'type': 'boolean'};
    }
    return result;
  }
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
