import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/harness.dart';
import 'package:flutter_agent_harness/policy_host.dart' show createPolicy;
import 'package:test/test.dart';

void main() {
  group('public MCP probe', () {
    late Directory workspace;
    late HarnessPolicy policy;
    late LocalCapabilities capabilities;
    const token = 'synthetic-mcp-credential';
    setUp(() {
      workspace = Directory.systemTemp.createTempSync('host-mcp');
      addTearDown(() => workspace.deleteSync(recursive: true));
      policy = createPolicy(
        PolicyOptions(),
        Workspace(workspace),
        null,
        workspace,
        [],
        (_) {},
      );
      capabilities = LocalCapabilities(
        {
          'mcp': {
            'preserved': {'command': 'unused'},
          },
        },
        environment: {'TOKEN': token},
      );
      addTearDown(capabilities.close);
    });

    test(
      'stdio returns descriptors without registering or invoking tools',
      () async {
        File(
          'test/fixtures/mcp_probe.sh',
        ).copySync('${workspace.path}/probe.sh');
        final server = <String, dynamic>{
          'type': 'stdio',
          'command': 'sh',
          'args': ['probe.sh'],
        };
        expect(await capabilities.probeMcpServer(server, policy: policy), [
          {
            'name': 'count',
            'description': 'Count records',
            'inputSchema': {'type': 'object'},
          },
        ]);
        expect(File('${workspace.path}/probe.trace').readAsLinesSync(), [
          'started',
          'initialize',
          'initialized',
          'list',
          'closed',
        ]);
        expect(server['args'], ['probe.sh']);
        expect(capabilities.configuration['mcp'].keys, ['preserved']);
      },
      skip: Platform.isWindows ? 'POSIX stdio fixture' : false,
    );

    for (final (legacy, timeOut) in [
      (false, false),
      (true, false),
      (false, true),
    ]) {
      test(
        legacy
            ? 'legacy SSE starts with GET'
            : timeOut
            ? 'timeout closes negotiated HTTP session'
            : 'Streamable HTTP lists and closes session',
        () async {
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => server.close(force: true));
          HttpResponse? events;
          final methods = <String>[];
          var ended = false;
          server.listen((request) async {
            final response = request.response;
            expect(request.headers.value('authorization'), 'Bearer $token');
            if (request.method == 'GET') {
              if (!legacy) {
                response.statusCode = 405;
                await response.close();
                return;
              }
              methods.add('GET');
              events = response;
              response.bufferOutput = false;
              response.headers.contentType = ContentType(
                'text',
                'event-stream',
              );
              response.write('event: endpoint\ndata: /messages\n\n');
              await response.flush();
              return;
            }
            if (request.method == 'DELETE') {
              expect(request.headers.value('mcp-session-id'), 'probe-1');
              ended = true;
              await response.close();
              return;
            }
            expect(request.uri.path, legacy ? '/messages' : '/mcp');
            final msg =
                jsonDecode(await utf8.decoder.bind(request).join()) as Json;
            final method = msg['method'] as String;
            methods.add(method);
            if (!msg.containsKey('id')) {
              response.statusCode = 202;
              await response.close();
              return;
            }
            if (method == 'tools/list' && timeOut) return;
            final result = switch (method) {
              'initialize' => {
                'protocolVersion': legacy ? '2024-11-05' : '2025-06-18',
                'capabilities': {'tools': {}},
              },
              'tools/list' => {
                'tools': [
                  {
                    'name': 'list',
                    'description': 'echo $token',
                    'inputSchema': {'type': 'object'},
                  },
                ],
              },
              _ => throw StateError('Unexpected MCP method'),
            };
            final data = jsonEncode({
              'jsonrpc': '2.0',
              'id': msg['id'],
              'result': result,
            });
            if (legacy) {
              response.statusCode = 202;
              await response.close();
              events!.write('event: message\ndata: $data\n\n');
              await events!.flush();
            } else {
              if (method == 'initialize')
                response.headers.set('mcp-session-id', 'probe-1');
              response.headers.contentType = ContentType.json;
              response.write(data);
              await response.close();
            }
          });

          final probe = capabilities.probeMcpServer(
            {
              'type': legacy ? 'sse' : 'streamable-http',
              'url': 'http://127.0.0.1:${server.port}/mcp',
              'secretEnv': ['TOKEN'],
              'headers': {'Authorization': r'Bearer ${TOKEN}'},
            },
            policy: policy,
            timeout: timeOut
                ? const Duration(milliseconds: 400)
                : const Duration(seconds: 5),
          );
          if (timeOut) {
            await expectLater(
              probe,
              throwsA(
                isA<ToolFailure>().having(
                  (e) => e.reason,
                  'reason',
                  'mcpTimeout',
                ),
              ),
            );
          } else {
            expect(await probe, [
              {
                'name': 'list',
                'description': 'echo [redacted]',
                'inputSchema': {'type': 'object'},
              },
            ]);
          }
          expect(methods, [
            if (legacy) 'GET',
            'initialize',
            'notifications/initialized',
            'tools/list',
          ]);
          expect(ended, !legacy);
        },
      );
    }
  });
}
