import 'package:path/path.dart' as p;

class UserPaths {
  final Map<String, String> env, flags;
  final bool windows;
  final p.Context ctx;
  UserPaths(String os, String cwd, this.env, this.flags)
    : windows = os == 'windows',
      ctx = p.Context(
        style: os == 'windows' ? p.Style.windows : p.Style.posix,
        current: cwd,
      );
  String? get home => env[windows ? 'USERPROFILE' : 'HOME'];
  String absolute(String value) {
    if (value.startsWith('~/')) {
      final root = home;
      if (root == null)
        throw const FormatException('Cannot expand home directory.');
      value = ctx.join(root, value.substring(2));
    }
    return ctx.normalize(ctx.absolute(value));
  }

  String base(String key, List<String> fallback) {
    final value = env[key];
    if (value != null && ctx.isAbsolute(value)) return value;
    if (home == null)
      throw const FormatException(
        'Cannot determine the home directory; pass --config and --store.',
      );
    return ctx.joinAll([home!, ...fallback]);
  }

  String get config => absolute(
    flags['--config'] ??
        env['HARNESS_CONFIG'] ??
        ctx.join(
          windows
              ? base('APPDATA', ['AppData', 'Roaming'])
              : base('XDG_CONFIG_HOME', ['.config']),
          'flutter-agent-harness',
          'config.json',
        ),
  );
  String store([String? stored]) => absolute(
    flags['--store'] ??
        env['HARNESS_STORE'] ??
        stored ??
        ctx.join(
          windows
              ? base('LOCALAPPDATA', ['AppData', 'Local'])
              : base('XDG_DATA_HOME', ['.local', 'share']),
          'flutter-agent-harness',
          'store',
        ),
  );
}
