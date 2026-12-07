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
      final green = evaluate('safe', 'coding', 'edit_file', 'write', path, [
        allow,
        grant,
      ]);
      expect(green['deciding']['code'], 'sessionGrant');
      final blocked = evaluate('yolo', 'coding', 'edit_file', 'write', path, [
        allow,
        grant,
        deny,
      ], foldCase: true);
      expect(blocked['deciding']['code'], 'ruleDeny');
      expect(
        blocked['matches'].where((r) => r['overriddenBy'] == 'deny').length,
        2,
      );
    },
  );
  test('saved command allows match only their approved confinement', () {
    const command = {
      'kind': 'command',
      'executable': 'dart',
      'resolved': '/usr/bin/dart',
      'argsPrefix': ['check.dart'],
      'cwd': '.',
    };
    const verified = {
      ...command,
      'isolation': 'seatbelt',
      'sandboxMode': 'workspaceWrite',
    };
    const fallback = {...command, 'isolation': 'none'};
    Map<String, dynamic> verdict(
      Map<String, Object> resource,
      Map<String, Object> rule,
    ) => evaluate('safe', 'coding', 'run_command', 'exec', resource, [rule]);
    for (final id in ['grantId', 'ruleId']) {
      final allow = {
        'effect': 'allow',
        id: 'saved',
        'scope': ruleScope(verified),
      };
      expect(verdict(verified, allow)['verdict'], 'allow');
      expect(verdict(fallback, allow)['verdict'], 'ask');
      expect(
        verdict({...verified, 'isolation': 'bubblewrap'}, allow)['verdict'],
        'ask',
      );
      final readOnly = {...verified, 'sandboxMode': 'readOnly'};
      expect(
        verdict(verified, {...allow, 'scope': ruleScope(readOnly)})['verdict'],
        'ask',
      );

      final legacy = {...allow, 'scope': command};
      expect(verdict(verified, legacy)['verdict'], 'ask');
      expect(verdict(fallback, legacy)['verdict'], 'ask');
      expect(
        verdict(fallback, {...allow, 'scope': ruleScope(fallback)})['verdict'],
        'allow',
      );
      expect(
        verdict(fallback, {...legacy, 'effect': 'deny'})['verdict'],
        'deny',
      );
      expect(
        verdict(fallback, {...allow, 'effect': 'deny'})['verdict'],
        'deny',
      );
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
