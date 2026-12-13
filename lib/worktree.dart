import 'dart:io';

import 'package:path/path.dart' as p;

import 'runtime.dart';

final class WorktreeLease {
  const WorktreeLease(this.root, this.directory, this.branchRef, this.base);
  final String root, directory, branchRef, base;
}

/// All Git operations are host-owned. Models only see confined workspace tools.
final class WorktreeManager {
  WorktreeManager(Directory store)
    : directory = Directory(p.join(store.path, 'worktrees'));

  final Directory directory;

  static void _checkId(String id) {
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) {
      throw ArgumentError('Invalid task ID');
    }
  }

  String _branch(String id) => 'harness/task-${id.substring(0, 16)}';
  String _path(String id) => p.join(directory.path, id);

  ProcessResult _run(
    String root,
    List<String> args, {
    Map<String, String> environment = const {},
    List<String> settings = const [],
  }) => Process.runSync(
    '/usr/bin/git',
    [
      '-c',
      'core.hooksPath=/dev/null',
      '-c',
      'core.fsmonitor=false',
      '-c',
      'commit.gpgSign=false',
      '-c',
      'submodule.recurse=false',
      '-c',
      'core.quotePath=false',
      ...settings,
      ...args,
    ],
    workingDirectory: root,
    includeParentEnvironment: false,
    environment: {
      'PATH': '/usr/bin:/bin',
      'GIT_TERMINAL_PROMPT': '0',
      'GIT_OPTIONAL_LOCKS': '0',
      'GIT_CONFIG_NOSYSTEM': '1',
      'GIT_CONFIG_GLOBAL': '/dev/null',
      ...environment,
    },
  );

  String _git(
    String root,
    List<String> args, {
    Map<String, String> environment = const {},
  }) {
    final checkout =
        const {'add', 'merge'}.contains(args.first) ||
        args.first == 'worktree' && args[1] == 'add';
    final result = _run(
      root,
      args,
      environment: environment,
      settings: checkout ? _disabledFilters(root) : const [],
    );
    if (result.exitCode != 0)
      throw ToolFailure('taskGitOperationFailed', {'operation': args.first});
    return result.stdout as String;
  }

  List<String> _disabledFilters(String root) {
    // A child can edit .gitattributes. Checkout and staging must not launch
    // repository-configured filter commands on those model-controlled paths.
    final result = _run(root, [
      'config',
      '--name-only',
      '--get-regexp',
      r'^filter\.',
    ]);
    if (result.exitCode == 1) return const [];
    if (result.exitCode != 0) throw ToolFailure('taskGitConfigUnavailable');
    final settings = (result.stdout as String).split('\n');
    final drivers = {
      for (final setting in settings)
        if (setting.lastIndexOf('.') > 6)
          setting.substring(0, setting.lastIndexOf('.')),
    };
    return [
      for (final driver in drivers) ...[
        '-c',
        '$driver.clean=',
        '-c',
        '$driver.smudge=',
        '-c',
        '$driver.process=',
        '-c',
        '$driver.required=false',
      ],
    ];
  }

  WorktreeLease acquire(
    String root,
    String id, {
    required void Function() beforeCreate,
  }) {
    _checkId(id);
    final gitRoot = _git(root, ['rev-parse', '--show-toplevel']).trim();
    if (!p.equals(Directory(gitRoot).resolveSymbolicLinksSync(), root)) {
      throw ToolFailure('taskWorkspaceMustBeRepositoryRoot');
    }
    directory.createSync(recursive: true);
    if (FileSystemEntity.typeSync(directory.path, followLinks: false) !=
            FileSystemEntityType.directory ||
        FileSystemEntity.typeSync(_path(id), followLinks: false) !=
            FileSystemEntityType.notFound) {
      throw ToolFailure('taskWorktreePathUnavailable');
    }
    final base = _git(root, ['rev-parse', '--verify', 'HEAD^{commit}']).trim();
    beforeCreate();
    _git(root, ['worktree', 'add', '-b', _branch(id), '--', _path(id), base]);
    return WorktreeLease(root, _path(id), 'refs/heads/${_branch(id)}', base);
  }

  Json _capture(WorktreeLease lease) {
    _git(lease.directory, ['add', '-A', '--', '.']);
    final changed = _git(lease.directory, [
      'diff',
      '--cached',
      '--no-renames',
      '--name-only',
      '-z',
      lease.base,
    ]).split('\x00').where((file) => file.isNotEmpty).toList();
    final tree = _git(lease.directory, ['write-tree']).trim();
    final summary = _git(lease.directory, [
      'diff',
      '--cached',
      '--stat',
      lease.base,
    ]).trimRight();
    return {
      'baseCommit': lease.base,
      'tree': tree,
      'branchRef': lease.branchRef,
      'changedFiles': changed,
      'diffSummary': summary,
    };
  }

  Json prepareReview(WorktreeLease lease) {
    final artifacts = _capture(lease);
    final commit = _git(
      lease.root,
      [
        'commit-tree',
        artifacts['tree'] as String,
        '-p',
        lease.base,
        '-m',
        'Harness task ${p.basename(lease.directory)}',
      ],
      environment: const {
        'GIT_AUTHOR_NAME': 'Harness',
        'GIT_AUTHOR_EMAIL': 'harness@localhost',
        'GIT_COMMITTER_NAME': 'Harness',
        'GIT_COMMITTER_EMAIL': 'harness@localhost',
      },
    ).trim();
    _git(lease.root, ['update-ref', lease.branchRef, commit, lease.base]);
    return {...artifacts, 'reviewCommit': commit};
  }

  /// A host explicitly supplies the reviewed tree hash. Verify without staging
  /// and fast-forward a clean workspace only while its HEAD still matches.
  String verifyReview(
    String root,
    String id,
    Json artifacts,
    String reviewedTree,
  ) {
    _checkId(id);
    final base = artifacts['baseCommit'] as String;
    final lease = WorktreeLease(
      root,
      _path(id),
      'refs/heads/${_branch(id)}',
      base,
    );
    if (reviewedTree != artifacts['tree'] ||
        _git(root, ['rev-parse', 'HEAD']).trim() != base ||
        _git(root, [
          'status',
          '--porcelain',
          '--untracked-files=normal',
        ]).isNotEmpty) {
      throw ToolFailure('taskMergePreconditionFailed');
    }
    final commit = artifacts['reviewCommit'] as String;
    // Capturing a review stages changes. Verification must never touch the
    // real index, including when staged content differs from the worktree.
    if (FileSystemEntity.typeSync(lease.directory, followLinks: false) !=
            FileSystemEntityType.directory ||
        !unchangedSinceReview(id, artifacts) ||
        _git(root, ['rev-parse', lease.branchRef]).trim() != commit ||
        _git(root, ['rev-parse', '$commit^{tree}']).trim() != reviewedTree ||
        _git(root, ['rev-parse', '$commit^']).trim() != base) {
      throw ToolFailure('taskReviewStale');
    }
    return commit;
  }

  void integrate(String root, String commit) {
    _git(root, ['merge', '--ff-only', '--no-autostash', commit]);
  }

  bool containsCommit(String root, String commit) =>
      _run(root, ['merge-base', '--is-ancestor', commit, 'HEAD']).exitCode == 0;

  // Recovery and expiry must not force-remove edits made after review.
  bool unchangedSinceReview(String id, Json artifacts) {
    _checkId(id);
    final path = _path(id);
    if (FileSystemEntity.typeSync(path, followLinks: false) ==
        FileSystemEntityType.notFound)
      return true;
    return _git(path, ['rev-parse', 'HEAD']).trim() ==
            artifacts['reviewCommit'] &&
        _git(path, ['symbolic-ref', 'HEAD']).trim() ==
            'refs/heads/${_branch(id)}' &&
        _run(path, [
              'diff',
              '--cached',
              '--quiet',
              artifacts['reviewCommit'] as String,
              '--',
            ]).exitCode ==
            0 &&
        _git(path, [
          'status',
          '--porcelain',
          '--untracked-files=all',
          '--ignored',
        ]).isEmpty;
  }

  void remove(String root, String id, {bool reviewed = false}) {
    _checkId(id);
    final worktrees = _git(root, [
      'worktree',
      'list',
      '--porcelain',
      '-z',
    ]).split('\x00');
    if (worktrees.contains('worktree ${_path(id)}')) {
      _git(root, [
        'worktree',
        'remove',
        if (!reviewed) '--force',
        '--',
        _path(id),
      ]);
    } else if (!reviewed &&
        FileSystemEntity.typeSync(_path(id), followLinks: false) ==
            FileSystemEntityType.directory) {
      Directory(_path(id)).deleteSync(recursive: true);
    }
    if (_run(root, [
          'show-ref',
          '--verify',
          '--quiet',
          'refs/heads/${_branch(id)}',
        ]).exitCode ==
        0) {
      _git(root, ['branch', '-D', '--', _branch(id)]);
    }
  }
}

/// Confines Dart file tools to the shared view or isolated checkout. Child
/// shell/capability tools aren't built in, so they cannot bypass this view.
String confinedTaskPath(String path, Iterable<String> privatePaths) {
  String comparable(String value) =>
      Platform.isMacOS || Platform.isWindows ? value.toLowerCase() : value;
  final actual = comparable(path);
  final parts = p.split(actual);
  if (parts.any((part) => part.toLowerCase() == '.git') ||
      privatePaths.any(
        (root) =>
            p.equals(actual, comparable(root)) ||
            p.isWithin(comparable(root), actual),
      )) {
    throw ToolFailure('outsideTaskView');
  }
  return path;
}
