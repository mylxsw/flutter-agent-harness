import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/harness.dart';
import 'package:harness_cli/harness_cli.dart' show HarnessHost;
import 'package:harness_cli/src/app/config.dart' show Settings;
import 'package:harness_cli/src/app/agent_settings.dart';
import 'package:harness_cli/src/app/workspace_capabilities.dart';
import 'package:test/test.dart';
import 'support/cli_terminal.dart';

void main() {
  for (final delete in [false, true]) {
    test(
      'only effective project MCP changes revoke a cached agent (delete: $delete)',
      () {
        final root = Directory.systemTemp.createTempSync();
        addTearDown(() => root.deleteSync(recursive: true));
        final work = Directory('${root.path}/work')..createSync();
        final scope = work.resolveSymbolicLinksSync();
        final project = File('$scope/.mcp.json');
        const server = {'url': 'http://127.0.0.1:1/fixture-a'};
        void write(Object allowed, String unrelated) =>
            project.writeAsStringSync(
              jsonEncode({
                'mcpServers': {'allowed': allowed, 'unrelated': unrelated},
              }),
            );
        write(server, 'fixture-a');
        final config = File('${root.path}/settings.json')
          ..writeAsStringSync(
            jsonEncode({
              'schemaVersion': 2,
              'agents': {
                'proofreader': {
                  'model': 'scripted',
                  'instructions': 'Review.',
                  'mcp': ['allowed'],
                },
              },
              'capabilities': {
                scope: {
                  'mcpTrust': {'allowed': mcpFingerprint('allowed', server)},
                },
              },
            }),
          );
        final settings = Settings(
          HarnessHost(TestTerminal([]), Platform.operatingSystem, {
            'HARNESS_STORE': root.path,
            'HARNESS_CONFIG': config.path,
          }, work),
          {},
        );
        final binding = configuredAgent(
          settings,
          scope,
          selection: 'proofreader',
        )!;
        binding.checkAuthority();
        write(server, 'fixture-b');
        binding.checkAuthority();
        final length = project.lengthSync();
        if (delete) {
          project.deleteSync();
        } else {
          write({'url': 'http://127.0.0.1:1/fixture-b'}, 'fixture-b');
          expect(project.lengthSync(), length);
        }
        expect(binding.checkAuthority, throwsFormatException);
      },
    );
  }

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
  test(
    'connected aliases follow a same-name workspace override in one turn',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/work')..createSync();
      final workspace = work.resolveSymbolicLinksSync();
      final file = File('${root.path}/settings.json');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        final res = req.response;
        if (req.method != 'POST') {
          res.statusCode = 405;
          await res.close();
          return;
        }
        final msg = jsonDecode(await utf8.decoder.bind(req).join());
        if (msg['id'] == null) {
          res.statusCode = 202;
          await res.close();
          return;
        }
        final result = msg['method'] == 'initialize'
            ? {
                'protocolVersion': '2025-06-18',
                'capabilities': {'tools': {}},
              }
            : {
                'tools': [
                  {
                    'name': req.uri.pathSegments.last,
                    'inputSchema': {'type': 'object'},
                  },
                ],
              };
        res.headers.contentType = ContentType.json;
        res.write(
          jsonEncode({'jsonrpc': '2.0', 'id': msg['id'], 'result': result}),
        );
        await res.close();
      });
      Json source(String name) => {
        'one': {'url': 'http://127.0.0.1:${server.port}/$name'},
      };
      void configure(bool override) => file.writeAsStringSync(
        jsonEncode({
          'schemaVersion': 2,
          'mcpServers': source('global'),
          if (override)
            'capabilities': {
              workspace: {'mcpServers': source('local')},
            },
        }),
      );
      configure(false);
      final settings = Settings(
        HarnessHost(TestTerminal([]), Platform.operatingSystem, {
          'HARNESS_STORE': root.path,
          'HARNESS_CONFIG': file.path,
        }, work),
        {},
      );
      final caps = workspaceLocalCapabilities(settings, workspace);
      addTearDown(caps.close);
      final store = SessionStore(Directory('${root.path}/data'));
      final session = DurableSession(store.create(work), store: store);
      addTearDown(session.close);
      var step = 0;
      final aliases = <List<String>>[];
      await session.submit(
        'turn',
        'test',
        (h, tools) async {
          aliases.add(tools.keys.where((k) => k.startsWith('mcp__')).toList());
          switch (step++) {
            case 0 || 2 || 4:
              return Reply.call('mcp_discover', {'id': 'mcp:one'});
            case 1 || 3:
              configure(step == 2);
              return Reply.call('capability_discover', {});
            default:
              return Reply.answer('done');
          }
        },
        (_) async => true,
        policy: PolicyOptions(capabilities: caps.tools),
      );
      expect(aliases, [
        [],
        ['mcp__one__global'],
        [],
        ['mcp__one__local'],
        [],
        ['mcp__one__global'],
      ]);
    },
  );
}
