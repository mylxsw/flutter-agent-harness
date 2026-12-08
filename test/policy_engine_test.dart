import 'package:flutter_agent_harness/policy.dart';
import 'package:test/test.dart';

void main() {
  test(
    'session grants take precedence over workspace allows and both yield to a deny',
    () {
      final path = {'kind': 'path', 'path': 'src/calc.dart', 'match': 'exact'};
      final rule = {
        'tool': 'edit_file',
        'toolMajor': 1,
        'scope': path,
        'role': 'coding',
        'effect': 'allow',
      };
      final grant = {...rule, 'grantId': 'grant'};
      final allow = {...rule, 'ruleId': 'allow'};
      final deny = {
        ...rule,
        'effect': 'deny',
        'ruleId': 'deny',
        'role': null,
        'scope': {'kind': 'path', 'match': 'prefix', 'path': 'SRC/'},
      };
      final green = evaluate('default', 'coding', 'edit_file', 'write', path, [
        allow,
        grant,
      ]);
      expect(green['deciding']['code'], 'sessionGrant');
      final blocked = evaluate(
        'bypassPermissions',
        'coding',
        'edit_file',
        'write',
        path,
        [allow, grant, deny],
        foldCase: true,
      );
      expect(blocked['deciding']['code'], 'ruleDeny');
      expect(
        blocked['matches'].where((r) => r['overriddenBy'] == 'deny').length,
        2,
      );
    },
  );
  test('saved commands match across sandbox states and plan blocks them', () {
    const command = {
      'kind': 'command',
      'executable': 'dart',
      'resolved': '/usr/bin/dart',
      'argsPrefix': ['check.dart'],
      'cwd': '.',
    };
    final allow = {
      'effect': 'allow',
      'ruleId': 'saved',
      'scope': ruleScope({...command, 'isolation': 'seatbelt'}),
    };
    for (final isolation in ['seatbelt', 'bubblewrap', 'none']) {
      final resource = {...command, 'isolation': isolation};
      expect(
        evaluate('default', 'coding', 'run_command', 'exec', resource, [
          allow,
        ])['verdict'],
        'allow',
      );
      expect(
        evaluate('plan', 'coding', 'run_command', 'exec', resource, [
          allow,
        ])['verdict'],
        'deny',
      );
    }
  });

  test('permission mode names are case-sensitive', () {
    for (final mode in permissionModes) {
      expect(parsePermissionMode(mode), mode);
    }
    for (final mode in [
      'safe',
      'semi_auto',
      'yolo',
      'Plan',
      'acceptedits',
      '',
    ]) {
      expect(() => parsePermissionMode(mode), throwsFormatException);
    }
  });

  test(
    'executable aliases to launchers and inline-code flags are once-only',
    () {
      for (final s in [
        {
          'executable': 'shell-alias',
          'resolved': '/bin/bash',
          'argsPrefix': ['script.sh'],
        },
        {
          'executable': 'dart',
          'resolved': '/usr/bin/dart',
          'argsPrefix': ['--eval', '1'],
        },
        {
          'executable': 'dart',
          'resolved': '/usr/bin/dart',
          'argsPrefix': ['*'],
        },
      ])
        expect(bounded({'kind': 'command', ...s}), false, reason: s.toString());
    },
  );
}
