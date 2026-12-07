import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

enum SandboxMode { readOnly, workspaceWrite, dangerFullAccess }

final class SandboxPolicy {
  final String workspace;
  final SandboxMode mode;
  final bool network;
  final String? scratch;
  final Set<String> maskedPaths;

  SandboxPolicy(
    this.workspace, {
    this.mode = SandboxMode.workspaceWrite,
    this.network = false,
    Iterable<String> privatePaths = const [],
  }) : scratch = null,
       maskedPaths = Set.unmodifiable({
         for (final path in _privatePaths(privatePaths)) ...[
           p.normalize(p.absolute(path)),
           _canonical(path),
         ],
       });

  SandboxPolicy._(
    this.workspace,
    this.mode,
    this.network,
    this.maskedPaths,
    this.scratch,
  );

  SandboxPolicy withNetwork(bool network) =>
      SandboxPolicy._(workspace, mode, network, maskedPaths, scratch);

  /// Allow a host-created temporary directory without changing workspace access.
  SandboxPolicy withScratch(String path, {required String runnerDirectory}) =>
      SandboxPolicy._(
        workspace,
        mode,
        network,
        Set.unmodifiable({...maskedPaths, _canonical(runnerDirectory)}),
        _canonical(path),
      );

  static Iterable<String> _privatePaths(Iterable<String> extra) sync* {
    final env = Platform.environment;
    final home = env['HOME'];
    if (home != null && p.isAbsolute(home)) {
      for (final relative in [
        '.ssh',
        '.aws',
        '.gnupg',
        '.config/flutter-agent-harness',
        '.local/share/flutter-agent-harness',
      ]) {
        yield p.join(home, relative);
      }
    }
    for (final key in ['XDG_CONFIG_HOME', 'XDG_DATA_HOME']) {
      final base = env[key];
      if (base != null && p.isAbsolute(base)) {
        yield p.join(base, 'flutter-agent-harness');
      }
    }
    for (final key in ['HARNESS_CONFIG', 'HARNESS_STORE']) {
      final path = env[key];
      if (path != null && p.isAbsolute(path)) yield path;
    }
    yield* extra;
  }
}

/// Canonicalize the existing prefix so aliases such as /var on macOS receive
/// the same protection even before a private file has been created.
String _canonical(String path) {
  final full = p.normalize(p.absolute(path));
  try {
    return File(full).resolveSymbolicLinksSync();
  } on FileSystemException {
    final parent = p.dirname(full);
    return parent == full ? full : p.join(_canonical(parent), p.basename(full));
  }
}

typedef SandboxLaunch = ({String executable, List<String> arguments});

abstract interface class SandboxBackend {
  String get mechanism;

  SandboxLaunch wrap(
    SandboxPolicy policy,
    String executable,
    List<String> arguments,
  );
}

final class UnsandboxedFallback implements SandboxBackend {
  const UnsandboxedFallback();

  @override
  String get mechanism => 'none';

  @override
  SandboxLaunch wrap(
    SandboxPolicy policy,
    String executable,
    List<String> arguments,
  ) => (executable: executable, arguments: arguments);
}

final class SeatbeltSandbox implements SandboxBackend {
  static const program = '/usr/bin/sandbox-exec';

  const SeatbeltSandbox();

  @override
  String get mechanism => 'seatbelt';

  @override
  SandboxLaunch wrap(
    SandboxPolicy policy,
    String executable,
    List<String> arguments,
  ) {
    if (policy.mode == SandboxMode.dangerFullAccess) {
      return (executable: executable, arguments: arguments);
    }
    final profile = [
      '(version 1)',
      '(allow default)',
      '(deny file-write*)',
      '(allow file-write-data (literal "/dev/null"))',
      if (policy.mode == SandboxMode.workspaceWrite)
        '(allow file-write* (subpath ${jsonEncode(policy.workspace)}))',
      if (policy.scratch case final scratch?)
        '(allow file-write* (subpath ${jsonEncode(scratch)}))',
      for (final path in policy.maskedPaths)
        '(deny file-read* file-write* (subpath ${jsonEncode(path)}))',
      '(deny signal (target others))',
      if (!policy.network) ...['(deny network*)', '(deny mach-lookup)'],
    ].join('\n');
    return (
      executable: program,
      arguments: ['-p', profile, executable, ...arguments],
    );
  }
}

final class BubblewrapSandbox implements SandboxBackend {
  final String program;
  const BubblewrapSandbox(this.program);

  static BubblewrapSandbox? find() {
    // The sandbox launcher is host infrastructure. Never resolve it through
    // the workspace, or through a model-supplied PATH or environment.
    for (final path in [
      '/usr/bin/bwrap',
      '/bin/bwrap',
      '/usr/local/bin/bwrap',
    ]) {
      if (File(path).existsSync()) return BubblewrapSandbox(path);
    }
    return null;
  }

  @override
  String get mechanism => 'bubblewrap';

  @override
  SandboxLaunch wrap(
    SandboxPolicy policy,
    String executable,
    List<String> arguments,
  ) {
    if (policy.mode == SandboxMode.dangerFullAccess) {
      return (executable: executable, arguments: arguments);
    }
    final maskedDirectories = policy.maskedPaths
        .where((path) => Directory(path).existsSync())
        .toSet();
    return (
      executable: program,
      arguments: [
        '--die-with-parent',
        '--unshare-pid',
        '--unshare-ipc',
        '--unshare-uts',
        '--unshare-user',
        '--disable-userns',
        '--cap-drop', 'ALL',
        if (!policy.network) '--unshare-net',
        '--ro-bind', '/', '/',
        '--dev', '/dev',
        '--proc', '/proc',
        // Hide host Unix sockets in the common per-user runtime directory.
        '--tmpfs', '/run',
        if (policy.mode == SandboxMode.workspaceWrite) ...[
          '--bind',
          policy.workspace,
          policy.workspace,
        ],
        if (policy.scratch case final scratch?) ...['--bind', scratch, scratch],
        // A parent mask already hides its descendants. Bubblewrap cannot
        // create another mount point inside that empty, read-only directory.
        for (final path in policy.maskedPaths.where(
          (path) => !maskedDirectories.any((dir) => p.isWithin(dir, path)),
        ))
          if (maskedDirectories.contains(path)) ...[
            '--tmpfs',
            path,
            '--remount-ro',
            path,
          ] else if (File(path).existsSync()) ...[
            '--ro-bind',
            '/dev/null',
            path,
          ],
        '--',
        executable,
        ...arguments,
      ],
    );
  }
}

final class SandboxVerification {
  final SandboxBackend backend;
  final SandboxPolicy policy;
  final String? failure;

  SandboxVerification._(this.backend, this.policy, [this.failure]);

  bool get verified => backend.mechanism != 'none';

  Map<String, dynamic> toJson() => {
    'available': verified,
    'mechanism': backend.mechanism,
    'mode': verified ? policy.mode.name : SandboxMode.dangerFullAccess.name,
    if (failure != null) 'reason': failure,
    if (!verified)
      'warning': 'OS sandbox unavailable. Shell commands require confirmation.',
  };

  static SandboxVerification detect(
    SandboxPolicy policy, {
    SandboxBackend? candidate,
  }) {
    if (policy.mode == SandboxMode.dangerFullAccess) {
      return SandboxVerification._(
        const UnsandboxedFallback(),
        policy,
        'disabled',
      );
    }
    candidate ??= Platform.isMacOS && File(SeatbeltSandbox.program).existsSync()
        ? const SeatbeltSandbox()
        : Platform.isLinux
        ? BubblewrapSandbox.find()
        : null;
    if (candidate == null) {
      return SandboxVerification._(
        const UnsandboxedFallback(),
        policy,
        'unavailable',
      );
    }

    try {
      if (_probe(candidate, policy))
        return SandboxVerification._(candidate, policy);
    } on Exception {
      // Launcher permissions, unsupported profiles, and unusable roots all
      // leave the host in the same unverified state.
    }
    return SandboxVerification._(
      const UnsandboxedFallback(),
      policy,
      'probeFailed',
    );
  }

  static bool _probe(SandboxBackend backend, SandboxPolicy policy) {
    // Use a host-owned directory distinct from the workspace. A workspace of
    // '/' (or a workspace that contains every usable probe root) cannot pass.
    Directory? outside;
    for (final base in [
      Directory.systemTemp.path,
      if (Platform.environment['HOME'] case final String home) home,
      '/tmp',
    ]) {
      final root = _canonical(base);
      if ([
        policy.workspace,
        ...policy.maskedPaths,
      ].any((path) => p.equals(path, root) || p.isWithin(path, root))) {
        continue;
      }
      try {
        outside = Directory(root).createTempSync('harness-sandbox-');
        break;
      } on FileSystemException {
        continue;
      }
    }
    if (outside == null) return false;
    Directory? inside;
    try {
      inside = Directory(policy.workspace).createTempSync('.harness-sandbox-');
      final insideFile = File(p.join(inside.path, 'write-probe'));
      final file = File(p.join(outside.path, 'write-probe'))
        ..writeAsStringSync('unchanged');
      for (final network in [false, true]) {
        final launch = backend.wrap(policy.withNetwork(network), '/bin/sh', [
          '-c',
          // Exit zero only if the shell ran and the host-writable file could
          // be read but could not be opened for writing in the child.
          r'IFS= read -r value < "$1"; [ "$value" = unchanged ] || exit 71; '
              r'if (printf escaped > "$1"); then exit 72; fi; '
              r'if (printf workspace > "$2"); then result=write; else result=read; fi; '
              r'printf "%s" "$result"',
          'harness-sandbox-probe',
          file.path,
          insideFile.path,
        ]);
        final result = Process.runSync(
          launch.executable,
          launch.arguments,
          workingDirectory: policy.workspace,
          environment: const {'PATH': '/usr/bin:/bin'},
          includeParentEnvironment: false,
        );
        final writable = policy.mode == SandboxMode.workspaceWrite;
        if (result.exitCode != 0 ||
            result.stdout != (writable ? 'write' : 'read') ||
            file.readAsStringSync() != 'unchanged' ||
            (writable
                ? insideFile.readAsStringSync() != 'workspace'
                : insideFile.existsSync())) {
          return false;
        }
      }
      return true;
    } finally {
      try {
        inside?.deleteSync(recursive: true);
      } finally {
        outside.deleteSync(recursive: true);
      }
    }
  }
}
