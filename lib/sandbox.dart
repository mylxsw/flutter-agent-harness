import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

final class SandboxPolicy {
  final String workspace;
  final bool enabled;
  final bool network;
  final String? scratch;
  final Set<String> maskedPaths;

  SandboxPolicy(
    this.workspace, {
    this.enabled = true,
    this.network = false,
    Iterable<String> privatePaths = const [],
  }) : scratch = null,
       maskedPaths = Set.unmodifiable({
         for (final path in privatePaths) ...[
           p.normalize(p.absolute(path)),
           _canonical(path),
         ],
       });

  SandboxPolicy._(
    this.workspace,
    this.enabled,
    this.network,
    this.maskedPaths,
    this.scratch,
  );

  SandboxPolicy withNetwork(bool network) =>
      SandboxPolicy._(workspace, enabled, network, maskedPaths, scratch);

  /// Allow a host-created temporary directory without changing workspace access.
  SandboxPolicy withScratch(String path, {String? runnerDirectory}) =>
      SandboxPolicy._(
        workspace,
        enabled,
        network,
        Set.unmodifiable({
          ...maskedPaths,
          if (runnerDirectory != null) _canonical(runnerDirectory),
        }),
        _canonical(path),
      );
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

/// Services that perform network I/O on a client's behalf. `(deny network*)`
/// covers sockets, so these brokers are the only remaining egress channel and
/// are kept closed by name while network access is withheld.
///
/// Denying `mach-lookup` wholesale instead is what this replaced, and it is not
/// safe: it also cuts off mDNSResponder (DNS), the code-signing check that
/// `securityd` performs at exec time, and LaunchServices registration. Under a
/// blanket deny a GUI process is killed with "Code Signature Invalid" or aborts
/// inside `_RegisterApplication` before it can draw anything.
const _networkBrokers = [
  '(deny mach-lookup (global-name "com.apple.dnssd.service"))',
  '(deny mach-lookup (global-name "com.apple.nsurlsessiond"))',
  '(deny mach-lookup (global-name "com.apple.networkd"))',
];

final class SeatbeltSandbox implements SandboxBackend {
  static const program = '/usr/bin/sandbox-exec';

  /// The per-user temporary directory. macOS resolves it through `confstr`
  /// rather than `$TMPDIR`, and Chrome's process singleton creates its Unix
  /// socket there. Commands inherit a private `$TMPDIR`, so the profile has to
  /// name this directory explicitly.
  static final String? _temporaryRoot = _resolveTemporaryRoot();

  static String? _resolveTemporaryRoot() {
    if (!Platform.isMacOS) return null;
    try {
      final result = Process.runSync('/usr/bin/getconf', [
        'DARWIN_USER_TEMP_DIR',
      ]);
      final path = (result.stdout as String).trim();
      return path.isEmpty ? null : _canonical(path);
    } on ProcessException {
      return null;
    }
  }

  const SeatbeltSandbox();

  @override
  String get mechanism => 'seatbelt';

  @override
  SandboxLaunch wrap(
    SandboxPolicy policy,
    String executable,
    List<String> arguments,
  ) {
    // Socket paths are compared literally against the canonical roots, so a
    // command reaches local IPC only inside directories it may write.
    final localRoots = [
      policy.workspace,
      if (policy.scratch case final scratch?) scratch,
      if (_temporaryRoot case final temporary?) temporary,
    ];
    final profile = [
      '(version 1)',
      '(allow default)',
      '(deny file-write*)',
      '(allow file-write-data (literal "/dev/null"))',
      '(allow file-write* (subpath ${jsonEncode(policy.workspace)}))',
      if (policy.scratch case final scratch?)
        '(allow file-write* (subpath ${jsonEncode(scratch)}))',
      // Creating the singleton socket directory needs no data writes, so the
      // shared temporary directory stays create-only.
      if (_temporaryRoot case final temporary?)
        '(allow file-write-create (subpath ${jsonEncode(temporary)}))',
      for (final path in policy.maskedPaths)
        '(deny file-read* file-write* (subpath ${jsonEncode(path)}))',
      '(deny signal (target others))',
      if (!policy.network) ...[
        '(deny network*)',
        for (final root in localRoots) ...[
          '(allow network-inbound (local unix-socket '
              '(subpath ${jsonEncode(root)})))',
          '(allow network-outbound (remote unix-socket '
              '(subpath ${jsonEncode(root)})))',
        ],
        ..._networkBrokers,
      ],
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
        '--bind', policy.workspace, policy.workspace,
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

const sandboxUnavailableNotice =
    'OS sandbox unavailable. Continuing without it.';

final class SandboxVerification {
  final SandboxBackend backend;
  final SandboxPolicy policy;
  final String? failure;

  SandboxVerification._(this.backend, this.policy, [this.failure]);

  bool get verified => backend.mechanism != 'none';

  Map<String, dynamic> toJson() => {
    'available': verified,
    'mechanism': backend.mechanism,
    'enabled': policy.enabled,
    if (failure != null) 'reason': failure,
    if (policy.enabled && !verified) 'warning': sandboxUnavailableNotice,
  };

  static SandboxVerification detect(
    SandboxPolicy policy, {
    SandboxBackend? candidate,
  }) {
    if (!policy.enabled) {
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
        if (result.exitCode != 0 ||
            result.stdout != 'write' ||
            file.readAsStringSync() != 'unchanged' ||
            insideFile.readAsStringSync() != 'workspace') {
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
