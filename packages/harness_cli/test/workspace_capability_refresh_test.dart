import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/harness.dart';
import 'package:harness_cli/harness_cli.dart' show HarnessHost;
import 'package:harness_cli/src/app/config.dart' show Settings;
import 'package:harness_cli/src/app/workspace_capabilities.dart';
import 'package:test/test.dart';
import 'support/cli_terminal.dart';

void main() {
  test(
    'same CLI turn sees workspace overrides, additions and removals',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/work')..createSync();
      final config = File('${root.path}/settings.json');
      final settings = Settings(
        HarnessHost(TestTerminal([]), Platform.operatingSystem, {
          'HARNESS_STORE': root.path,
          'HARNESS_CONFIG': config.path,
        }, work),
        {},
      );
      final workspace = work.resolveSymbolicLinksSync();
      final caps = workspaceLocalCapabilities(settings, workspace);
      addTearDown(caps.close);
      final store = SessionStore(Directory('${root.path}/data'));
      final session = DurableSession(store.create(work), store: store);
      addTearDown(session.close);
      var step = 0;
      final schemas = <Set<String>>[];
      final sources = <List>[];
      await session.submit(
        'run',
        'test',
        (h, tools) async {
          schemas.add(tools.keys.toSet());
          if (step > 0) sources.add(h.last['result']['mcp']);
          if (step == 2) return Reply.answer('done');
          config.writeAsStringSync(
            jsonEncode({
              'schemaVersion': 2,
              if (step++ == 0)
                'capabilities': {
                  workspace: {
                    'mcpServers': {
                      'one': {'url': 'https://example.invalid/mcp'},
                    },
                  },
                },
            }),
          );
          return Reply.call('capability_discover', {});
        },
        (_) async => true,
        policy: PolicyOptions(capabilities: caps.tools),
      );
      expect(schemas, hasLength(3));
      expect(sources.first.single['id'], 'mcp:one');
      expect(sources.last, isEmpty);
      for (final name in ['mcp_invoke', 'mcp_discover']) {
        expect(schemas.map((s) => s.contains(name)), [false, true, false]);
      }
    },
  );
}
