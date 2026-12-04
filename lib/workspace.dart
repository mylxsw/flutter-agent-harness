import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'runtime.dart';

Json fields(List<String> names, [List<String>? required]) => {
  'type': 'object',
  'properties': {
    for (final name in names) name: {'type': 'string'},
  },
  'required': required ?? names,
  'additionalProperties': false,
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
    final bytes = File(resolve(args['path'])).readAsBytesSync();
    return {
      'path': args['path'],
      'content': utf8.decode(bytes),
      'version': sha256.convert(bytes).toString(),
    };
  }

  Json search(Json args) {
    final matches = <Json>[], searched = <String>[];
    final entities = Directory(resolve(args['path'] ?? '.')).listSync(
      recursive: true,
      followLinks: false,
    )..sort((a, b) => a.path.compareTo(b.path));
    for (final entity in entities.whereType<File>()) {
      final path = relative(entity.path);
      try {
        final lines = const LineSplitter().convert(
          read({'path': path})['content'],
        );
        searched.add(path);
        for (var i = 0; i < lines.length; i++) {
          if (lines[i].contains(args['query'] as String))
            matches.add({'path': path, 'line': i + 1, 'text': lines[i]});
        }
      } on FormatException {
        continue;
      }
    }
    return {'searched': searched, 'matches': matches};
  }

  Tool mutation(bool create) {
    void validate(Json args) {
      final path = resolve(args['path']);
      final exists =
          FileSystemEntity.typeSync(path) != FileSystemEntityType.notFound;
      if (create
          ? exists
          : !exists || read(args)['version'] != args['expectedVersion'])
        throw Conflict();
    }

    return Tool(
      (args) {
        validate(args);
        final file = File(resolve(args['path']));
        final bytes = utf8.encode(args['content'] as String);
        if (create) {
          file.createSync(exclusive: true);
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
        return {'status': 'ok', 'version': sha256.convert(bytes).toString()};
      },
      validate: validate,
      diff: (args) {
        validate(args);
        final oldContent = create ? '' : read(args)['content'] as String;
        final newContent = args['content'] as String;
        final old = const LineSplitter().convert(oldContent);
        final lines = const LineSplitter().convert(newContent);
        const missingNewline = r'\ No newline at end of file';
        final path = args['path'];
        return [
          create ? '--- /dev/null' : '--- a/$path',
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
      schema: fields(['path', 'content', if (!create) 'expectedVersion']),
    );
  }

  Map<String, Tool> tools({bool writable = false}) => {
    if (writable) 'write_file': mutation(true),
    if (writable) 'edit_file': mutation(false),
    'list_dir': Tool(
      (args) => {
        'entries':
            Directory(resolve(args['path'] ?? '.'))
                .listSync(followLinks: false)
                .map((e) => relative(e.path))
                .toList()
              ..sort(),
      },
      schema: fields(['path'], []),
    ),
    'search_text': Tool(search, schema: fields(['query', 'path'], ['query'])),
    'read_file': Tool(read, schema: fields(['path'])),
  };
}
