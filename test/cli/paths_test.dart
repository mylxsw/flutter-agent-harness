import 'package:flutter_agent_harness/cli/paths.dart';
import 'package:test/test.dart';

void main() {
  for (final os in ['linux', 'macos', 'windows']) {
    test('$os path defaults and environment overrides', () {
      final windows = os == 'windows',
          home = os == 'windows' ? r'C:\Users\Ada' : '/home/ada';
      final env = {windows ? 'USERPROFILE' : 'HOME': home};
      UserPaths paths([Map<String, String> flags = const {}]) =>
          UserPaths(os, home, env, flags);
      final defaults = paths();
      expect(
        defaults.config,
        windows
            ? r'C:\Users\Ada\AppData\Roaming\flutter-agent-harness\config.json'
            : '/home/ada/.config/flutter-agent-harness/config.json',
      );
      expect(
        defaults.store(),
        windows
            ? r'C:\Users\Ada\AppData\Local\flutter-agent-harness\store'
            : '/home/ada/.local/share/flutter-agent-harness/store',
      );
      env[windows ? 'APPDATA' : 'XDG_CONFIG_HOME'] = windows
          ? r'C:\Config'
          : '/config';
      env[windows ? 'LOCALAPPDATA' : 'XDG_DATA_HOME'] = windows
          ? r'C:\Data'
          : '/data';
      expect(
        paths().config,
        startsWith(env[windows ? 'APPDATA' : 'XDG_CONFIG_HOME']!),
      );
      expect(
        paths().store(),
        startsWith(env[windows ? 'LOCALAPPDATA' : 'XDG_DATA_HOME']!),
      );
      env['HARNESS_STORE'] = windows ? r'C:\Else' : '/else';
      expect(paths().store(), env['HARNESS_STORE']);
      expect(
        paths({'--store': 'other'}).store(),
        windows ? r'C:\Users\Ada\other' : '/home/ada/other',
      );
    });
  }
}
