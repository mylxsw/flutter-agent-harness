import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/workspace.dart';
import 'package:path/path.dart' as p;

import 'workspace_info.dart';

/// Operator-editable context shared by CLI invocations for one worktree.
class ProjectMemory {
  static const _limit = 64 * 1024;
  final Directory store, root;
  ProjectMemory(this.store, this.root);

  File get file {
    final home = canonicalStorePath(store);
    if ([
      home,
      p.normalize(store.absolute.path),
    ].any((path) => p.equals(root.path, path) || p.isWithin(root.path, path))) {
      throw const FormatException(
        'Project memory requires a store outside the project root.',
      );
    }
    final relative = 'project-memory/${workspaceKey(root.path)}/MEMORY.md';
    final path = p.joinAll([home, ...relative.split('/')]);
    if (!Directory(home).existsSync()) return File(path);
    try {
      return File(Workspace(Directory(home)).resolve(relative));
    } on ArgumentError {
      throw const FormatException('Project memory does not follow symlinks.');
    }
  }

  String? read() {
    try {
      final target = file;
      switch (FileSystemEntity.typeSync(target.path, followLinks: false)) {
        case FileSystemEntityType.notFound:
          return null;
        case FileSystemEntityType.file:
          final handle = target.openSync();
          try {
            final bytes = handle.readSync(_limit + 1);
            if (bytes.length > _limit) {
              throw const FormatException('Project memory exceeds 64 KiB.');
            }
            try {
              final text = utf8.decode(bytes).trim();
              return text.isEmpty ? null : text;
            } on FormatException {
              throw const FormatException(
                'Project memory must be UTF-8 Markdown.',
              );
            }
          } finally {
            handle.closeSync();
          }
        default:
          throw const FormatException('Project memory must be a regular file.');
      }
    } on FileSystemException {
      throw const FormatException('Could not read project memory.');
    }
  }

  File forEditing() {
    final target = file;
    target.createSync(recursive: true);
    return file;
  }
}

/// Parse an operator's editor command without passing it to a shell.
List<String> editorArguments(Map<String, String> env, String os) {
  final command =
      [env['VISUAL'], env['EDITOR']]
          .whereType<String>()
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .firstOrNull ??
      (os == 'windows' ? 'notepad.exe' : 'vi');
  final token = RegExp(r'''\s*(?:"([^"]*)"|'([^']*)'|([^"'\s]+))(?=\s|$)''');
  final args = <String>[];
  var i = 0;
  while (i < command.length) {
    final match = token.matchAsPrefix(command, i);
    if (match == null)
      throw const FormatException('Invalid VISUAL or EDITOR command.');
    args.add(match[1] ?? match[2] ?? match[3]!);
    i = match.end;
  }
  if (args.first.isEmpty)
    throw const FormatException('Invalid VISUAL or EDITOR command.');
  return args;
}
