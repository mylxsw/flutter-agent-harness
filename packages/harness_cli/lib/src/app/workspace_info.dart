import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:crypto/crypto.dart';
import 'l10n.dart';

/// The nearest Git worktree root, including linked worktrees and submodules.
Directory projectRoot(Directory workspace) {
  var at = workspace;
  while (true) {
    final marker = FileSystemEntity.typeSync(
      p.join(at.path, '.git'),
      followLinks: false,
    );
    if (marker == FileSystemEntityType.directory ||
        marker == FileSystemEntityType.file)
      return at;
    final parent = at.parent;
    if (p.equals(parent.path, at.path)) return workspace;
    at = parent;
  }
}

String workspaceKey(String canonicalRoot) =>
    sha256.convert(utf8.encode(canonicalRoot)).toString();

String canonicalStorePath(Directory directory) {
  var ancestor = directory.absolute;
  while (!ancestor.existsSync()) {
    if (p.equals(ancestor.parent.path, ancestor.path))
      throw const FormatException('Invalid store path.');
    ancestor = ancestor.parent;
  }
  return p.normalize(
    p.join(
      ancestor.resolveSymbolicLinksSync(),
      p.relative(directory.absolute.path, from: ancestor.path),
    ),
  );
}

/// Project instructions read from the workspace root, in priority order.
const instructionFiles = ['AGENTS.md', 'CLAUDE.md'];

class ProjectNotes {
  final String name, text;
  const ProjectNotes(this.name, this.text);
  int get lines => text.trimRight().split('\n').length;

  /// The first instructions file found at the workspace root, up to 64 KiB.
  static ProjectNotes? find(Directory workspace) {
    for (final name in instructionFiles) {
      final file = File(p.join(workspace.path, name));
      try {
        if (!file.existsSync()) continue;
        var text = file.readAsStringSync();
        if (text.length > 65536) text = text.substring(0, 65536);
        if (text.trim().isEmpty) continue;
        return ProjectNotes(name, text);
      } on FileSystemException {
        continue;
      }
    }
    return null;
  }
}

class GitStatus {
  final String branch;
  final int changed;
  const GitStatus(this.branch, this.changed);

  /// Branch and the number of changed paths, or null outside a repository.
  static GitStatus? read(Directory workspace) {
    try {
      final result = Process.runSync(
        'git',
        ['status', '--porcelain=v1', '--branch', '--untracked-files=normal'],
        workingDirectory: workspace.path,
        environment: {'GIT_OPTIONAL_LOCKS': '0', 'LC_ALL': 'C'},
      );
      if (result.exitCode != 0) return null;
      final lines = (result.stdout as String)
          .split('\n')
          .where((l) => l.isNotEmpty)
          .toList();
      if (lines.isEmpty || !lines.first.startsWith('## ')) return null;
      var head = lines.first.substring(3);
      if (head.startsWith('No commits yet on ')) {
        head = head.substring('No commits yet on '.length);
      }
      final branch = head.split('...').first.split(' ').first;
      return GitStatus(branch, lines.length - 1);
    } on ProcessException {
      return null;
    }
  }
}

/// Workspace files for `@` completion, relative to the workspace.
List<String> workspaceFiles(Directory workspace, {int limit = 5000}) {
  try {
    // -z keeps non-ASCII names as they are instead of C-quoting them.
    final result = Process.runSync(
      'git',
      ['ls-files', '-z', '--cached', '--others', '--exclude-standard'],
      workingDirectory: workspace.path,
      environment: {'GIT_OPTIONAL_LOCKS': '0'},
      stdoutEncoding: null,
    );
    if (result.exitCode == 0) {
      return utf8
          .decode(result.stdout as List<int>, allowMalformed: true)
          .split('\x00')
          .where((l) => l.isNotEmpty)
          .take(limit)
          .toList();
    }
  } on ProcessException {
    // Fall back to walking the directory.
  }
  const skip = {
    '.git',
    '.dart_tool',
    'build',
    'node_modules',
    '.idea',
    '.gradle',
    'Pods',
    '.venv',
  };
  final out = <String>[];
  void walk(Directory dir, int depth) {
    if (depth > 8 || out.length >= limit) return;
    List<FileSystemEntity> entries;
    try {
      entries = dir.listSync(followLinks: false)
        ..sort((a, b) => a.path.compareTo(b.path));
    } on FileSystemException {
      return;
    }
    for (final e in entries) {
      final name = p.basename(e.path);
      if (e is Directory) {
        if (!skip.contains(name)) walk(e, depth + 1);
      } else if (e is File) {
        // Mentions use / on every platform, as git ls-files does.
        out.add(p.split(p.relative(e.path, from: workspace.path)).join('/'));
        if (out.length >= limit) return;
      }
    }
  }

  walk(workspace, 0);
  return out;
}

/// `~/code/app` for paths under the home directory.
String homePath(String path, Map<String, String> env) {
  final home = env['HOME'] ?? env['USERPROFILE'];
  if (home == null || home.isEmpty) return path;
  if (path == home) return '~';
  if (p.isWithin(home, path)) return '~/${p.relative(path, from: home)}';
  return path;
}

String ago(DateTime time, Lang l, {DateTime? now}) {
  final current = now ?? DateTime.now();
  final d = current.difference(time);
  if (d.inMinutes < 1) return l('just now', '刚刚');
  if (d.inHours < 1) return l('${d.inMinutes} min ago', '${d.inMinutes} 分钟前');
  if (d.inHours < 24 && current.day == time.day) {
    return l('${d.inHours} h ago', '${d.inHours} 小时前');
  }
  final yesterday = current.subtract(const Duration(days: 1));
  String two(int n) => n.toString().padLeft(2, '0');
  if (time.year == yesterday.year &&
      time.month == yesterday.month &&
      time.day == yesterday.day) {
    return l(
      'yesterday ${two(time.hour)}:${two(time.minute)}',
      '昨天 ${two(time.hour)}:${two(time.minute)}',
    );
  }
  const months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
  return l(
    '${months[time.month - 1]} ${two(time.day)}',
    '${two(time.month)}月${two(time.day)}日',
  );
}

/// `950`, `2.1k`, `168k`, `1.2M`.
String compactCount(int n) {
  if (n < 1000) return '$n';
  if (n < 10000) return '${(n / 1000).toStringAsFixed(1)}k';
  if (n < 1000000) return '${(n / 1000).round()}k';
  return '${(n / 1000000).toStringAsFixed(1)}M';
}

String seconds(Duration d) {
  final ms = d.inMilliseconds;
  if (ms < 10000) return '${(ms / 1000).toStringAsFixed(1)}s';
  if (ms < 60000) return '${ms ~/ 1000}s';
  return '${d.inMinutes}m${(d.inSeconds % 60).toString().padLeft(2, '0')}s';
}
