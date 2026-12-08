import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/rules.dart';
import 'package:harness_cli/harness_cli.dart';
import 'package:harness_cli/src/app/providers.dart';
import 'package:harness_cli/src/app/workspace_capabilities.dart';
import 'package:test/test.dart';

import 'support/cli_terminal.dart';

typedef Json = Map<String, dynamic>;

void main() {
  late Directory root, work, store;
  late File config;
  late HttpServer server;
  late List<Json> modelRequests;
  late List<String> mcpRequests;
  late int modelStatus, mcpStatus;
  setUp(() async {
    root = Directory.systemTemp.createTempSync('harness-doctor-test-');
    work = Directory('${root.path}/work')..createSync();
    store = Directory('${root.path}/absent/store');
    config = File('${root.path}/config.json');
    modelRequests = [];
    mcpRequests = [];
    modelStatus = HttpStatus.ok;
    mcpStatus = HttpStatus.ok;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final res = request.response;
      if (request.method != 'POST') {
        res.statusCode = HttpStatus.methodNotAllowed;
        await res.close();
        return;
      }
      final body = jsonDecode(await utf8.decoder.bind(request).join()) as Json;
      res.headers.contentType = ContentType.json;
      if (request.uri.path == '/mcp') {
        final method = body['method'] as String;
        mcpRequests.add(method);
        expect(request.headers.value('authorization'), 'Bearer mcp-key-secret');
        res.statusCode = mcpStatus;
        if (mcpStatus != HttpStatus.ok) {
          res.write('sensitive-mcp-response');
        } else if (method == 'notifications/initialized') {
          res.statusCode = HttpStatus.accepted;
        } else {
          res.write(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': body['id'],
              'result': method == 'initialize'
                  ? {
                      'protocolVersion': body['params']['protocolVersion'],
                      'capabilities': {'tools': {}},
                      'serverInfo': {
                        'name': 'sensitive-mcp-name',
                        'version': '1',
                      },
                    }
                  : {'tools': []},
            }),
          );
        }
      } else {
        modelRequests.add(body);
        res.statusCode = modelStatus;
        if (modelStatus != HttpStatus.ok) {
          res.write('{"error":{"message":"sensitive-model-response"}}');
        } else if (request.uri.path.endsWith('/responses')) {
          res.write(
            jsonEncode({
              'status': 'completed',
              'output': [
                {
                  'type': 'message',
                  'content': [
                    {'type': 'output_text', 'text': 'sensitive-model-response'},
                  ],
                },
              ],
            }),
          );
        } else if (request.uri.path.endsWith('/messages')) {
          res.write(
            '{"type":"message","content":[{"type":"text","text":"sensitive-model-response"}],"stop_reason":"end_turn"}',
          );
        } else if (request.uri.path.contains(':generateContent')) {
          res.write(
            '{"candidates":[{"content":{"parts":[{"text":"sensitive-model-response"}]},"finishReason":"STOP"}]}',
          );
        } else {
          res.write(
            '{"choices":[{"message":{"content":"sensitive-model-response"},"finish_reason":"stop"}]}',
          );
        }
      }
      await res.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
    root.deleteSync(recursive: true);
  });

  Json serverConfig() => {
    'url': 'http://127.0.0.1:${server.port}/mcp',
    'secretEnv': ['DOCTOR_MCP_KEY'],
    'headers': {'Authorization': r'Bearer ${DOCTOR_MCP_KEY}'},
  };

  void configure({Json extra = const {}, String? protocol}) {
    final adapter = protocol ?? providers.keys.first;
    config.writeAsStringSync(
      jsonEncode({
        'schemaVersion': 2,
        'defaultModel': 'operator',
        'policy': {'defaultPermissionMode': 'bypassPermissions'},
        'connections': {
          'operator': {
            'protocol': adapter,
            'baseUrl': 'http://127.0.0.1:${server.port}',
            'apiKeyEnv': 'DOCTOR_MODEL_KEY',
            'stream': false,
            'discovery': 'off',
          },
        },
        'aliases': {
          'operator': {'model': 'operator/sensitive-model-id'},
        },
        ...extra,
      }),
    );
  }

  Future<({int code, String output})> run(
    List<String> args, {
    bool key = true,
    String? path = '',
    String? storePath,
  }) async {
    final terminal = TestTerminal([]);
    final host = HarnessHost(terminal, Platform.operatingSystem, {
      'HARNESS_CONFIG': config.path,
      'HARNESS_STORE': storePath ?? store.path,
      'PATH': path ?? Platform.environment['PATH'] ?? '',
      'DOCTOR_MCP_KEY': 'mcp-key-secret',
      'ANTHROPIC_THINKING_BUDGET': '1024',
      if (key) 'DOCTOR_MODEL_KEY': 'model-key-secret',
    }, work);
    final code = await Harness(host).run(args);
    expect(terminal.errors, isEmpty);
    return (code: code, output: terminal.writes.join());
  }

  String status(String output, String id) {
    final checks = (jsonDecode(output) as Json)['checks'] as List;
    return (checks.cast<Json>().singleWhere(
      (row) => row['id'] == id,
    ))['status'];
  }

  for (final adapter in providers.keys) {
    test(
      'checks $adapter and MCP without persisting state or exposing input',
      () async {
        configure(
          protocol: adapter,
          extra: {
            'mcpServers': {'sensitive-name': serverConfig()},
          },
        );
        final original = config.readAsStringSync();
        final result = await run(['doctor', '--json']);
        expect(
          result.code,
          1,
          reason: result.output,
        ); // Missing PATH utilities.
        expect(jsonDecode(result.output)['exitCode'], result.code);
        for (final id in [
          'model',
          'mcp.1',
          'configDirectory',
          'configuration',
          'storage',
          'workspace',
        ]) {
          expect(status(result.output, id), 'ok', reason: result.output);
        }
        expect(status(result.output, 'rg'), 'warning');
        expect(status(result.output, 'git'), 'warning');
        expect(status(result.output, 'daemon'), 'skipped');
        expect(
          result.output,
          isNot(
            contains(RegExp('sensitive-|key-secret|127.0.0.1|config.json')),
          ),
        );
        expect(mcpRequests, [
          'initialize',
          'notifications/initialized',
          'tools/list',
        ]);
        expect(modelRequests, hasLength(1));
        expect(jsonEncode(modelRequests.single), contains('Reply with OK.'));
        if (adapter == 'anthropic') {
          expect(modelRequests.single['max_tokens'], 32);
          expect(modelRequests.single, isNot(contains('thinking')));
        }
        expect(config.readAsStringSync(), original);
        expect(store.parent.existsSync(), isFalse);
      },
    );
  }

  test(
    'handles HTTP failures, absent credentials and invalid model syntax',
    () async {
      configure(
        extra: {
          'mcpServers': {'sensitive-name': serverConfig()},
        },
      );
      modelStatus = HttpStatus.unauthorized;
      mcpStatus = HttpStatus.forbidden;
      final result = await run(['doctor', '--json']);
      expect(result.code, 2);
      expect(status(result.output, 'model'), 'error');
      expect(status(result.output, 'mcp.1'), 'error');
      expect(result.output, contains('HTTP 401'));
      expect(result.output, isNot(contains('sensitive-')));

      modelRequests.clear();
      final missing = await run(['doctor'], key: false);
      expect(missing.code, 2);
      expect(missing.output, contains('missing its API key'));
      final selection = await run(['doctor', '--profile', 'sensitive-profile']);
      expect(selection.code, 2);
      expect(selection.output, isNot(contains('sensitive-')));
      expect(modelRequests, isEmpty);
    },
  );

  test(
    'probes a project MCP source only with its pinned fingerprint',
    () async {
      const name = 'project-server';
      final project = File('${work.path}/.mcp.json');
      final source = serverConfig();
      project.writeAsStringSync(
        jsonEncode({
          'mcpServers': {name: source},
        }),
      );
      configure();
      final untrusted = await run(['doctor', '--json']);
      expect(status(untrusted.output, 'mcp.1.project'), 'warning');
      expect(mcpRequests, isEmpty);

      configure(
        extra: {
          'capabilities': {
            work.resolveSymbolicLinksSync(): {
              'mcpTrust': {name: mcpFingerprint(name, source)},
            },
          },
        },
      );
      final trusted = await run(['doctor', '--json']);
      expect(status(trusted.output, 'mcp.1'), 'ok');
      expect(mcpRequests, contains('tools/list'));
    },
  );

  test(
    'reports approval required and leaves the active MCP server untouched',
    () async {
      configure(
        extra: {
          'policy': {'defaultPermissionMode': 'default'},
          'mcpServers': {'sensitive-name': serverConfig()},
        },
      );
      final result = await run(['doctor', '--json']);
      expect(status(result.output, 'mcp.1'), 'warning');
      expect(result.output, contains('Discovery requires approval.'));
      expect(result.output, isNot(contains('sensitive-name')));
      expect(mcpRequests, isEmpty);

      final explicit = await run(['mcp', 'test', 'sensitive-name']);
      expect(explicit.code, 0, reason: explicit.output);
      expect(mcpRequests, contains('tools/list'));
    },
  );

  test(
    'untrusted project entry cannot mask effective operator MCP server',
    () async {
      const name = 'shared';
      File('${work.path}/.mcp.json').writeAsStringSync(
        jsonEncode({
          'mcpServers': {
            name: {'url': 'http://127.0.0.1:${server.port}/untrusted'},
          },
        }),
      );
      configure(
        extra: {
          'mcpServers': {name: serverConfig()},
        },
      );
      final result = await run(['doctor', '--json']);
      expect(status(result.output, 'mcp.1.project'), 'warning');
      expect(status(result.output, 'mcp.1'), 'ok');
      expect(mcpRequests, contains('tools/list'));
      expect(
        modelRequests,
        hasLength(1),
      ); // No request to the project endpoint.
    },
  );

  test('reports denied and malformed MCP sources without connecting', () async {
    configure(
      extra: {
        'mcpServers': {
          'denied': serverConfig(),
          'invalid': {'command': false},
        },
      },
    );
    RuleStore(
      Directory('${store.path}/policy'),
      work.resolveSymbolicLinksSync(),
    ).add({
      'role': 'coding',
      'effect': 'deny',
      'tool': 'mcp_discover',
      'toolMajor': 1,
      'scope': {'kind': 'any'},
    }, 'doctor-deny');
    final result = await run(['doctor', '--json']);
    expect(result.code, 2);
    expect(status(result.output, 'mcp.1'), 'error');
    expect(status(result.output, 'mcp.2'), 'error');
    expect(result.output, contains('MCP discovery is blocked by policy.'));
    expect(result.output, contains('Invalid active MCP configuration.'));
    expect(mcpRequests, isEmpty);
  });

  test(
    'MCP discovery follows the selected alias permissionMode in both directions',
    () async {
      void useTier(String defaultPermissionMode, String aliasTier) => configure(
        extra: {
          'policy': {'defaultPermissionMode': defaultPermissionMode},
          'aliases': {
            'operator': {
              'model': 'operator/sensitive-model-id',
              'permissionMode': aliasTier,
            },
          },
          'mcpServers': {'sensitive-name': serverConfig()},
        },
      );

      useTier('bypassPermissions', 'default');
      final restricted = await run([
        'doctor',
        '--json',
        '--profile',
        'operator',
      ]);
      expect(status(restricted.output, 'mcp.1'), 'warning');
      expect(mcpRequests, isEmpty);

      useTier('default', 'bypassPermissions');
      final permitted = await run([
        'doctor',
        '--json',
        '--profile',
        'operator',
      ]);
      expect(status(permitted.output, 'mcp.1'), 'ok');
      expect(mcpRequests, contains('tools/list'));

      mcpRequests.clear();
      useTier('bypassPermissions', 'bypassPermissions');
      final unknown = await run(['doctor', '--json', '--profile', 'unknown']);
      expect(status(unknown.output, 'model'), 'error');
      expect(status(unknown.output, 'mcp.1'), 'warning');
      expect(mcpRequests, isEmpty);
    },
  );

  test(
    'reports malformed config and unusable directory as structured errors',
    () async {
      config.writeAsStringSync('invalid config with sensitive-text');
      final result = await run([
        'doctor',
        '--json',
      ], storePath: '${config.path}/child');
      expect(result.code, 2);
      expect(status(result.output, 'configuration'), 'error');
      expect(status(result.output, 'storage'), 'error');
      expect(status(result.output, 'model'), 'skipped');
      expect(result.output, isNot(contains('sensitive-')));
    },
  );

  test('reports argument errors and an explicitly offline model', () async {
    for (final args in [
      ['doctor', '--json', 'extra'],
      ['doctor', '--json', '--unknown'],
      ['doctor', '--json', '--store'],
      ['doctor', '--json', '--sandbox', 'read_only'],
    ]) {
      final result = await run(args);
      expect(result.code, 2);
      expect(status(result.output, 'arguments'), 'error');
    }
    final offline = await run(['doctor', '--model', 'scripted:test', '--json']);
    expect(offline.code, 1);
    expect(status(offline.output, 'model'), 'warning');
    expect(status(offline.output, 'mcp'), 'skipped');
    expect(config.existsSync(), isFalse);
    expect(modelRequests, isEmpty);
  });
}
