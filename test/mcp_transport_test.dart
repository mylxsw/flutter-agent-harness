import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/local_capabilities.dart';
import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/policy_host.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:flutter_agent_harness/src/capabilities/http_mcp.dart';
import 'package:flutter_agent_harness/src/capabilities/mcp_catalog.dart';
import 'package:flutter_agent_harness/src/capabilities/mcp_connection_manager.dart';
import 'package:flutter_agent_harness/src/capabilities/stdio_mcp.dart';
import 'package:flutter_agent_harness/workspace.dart';
import 'package:test/test.dart';

void main() {
  for (final (legacy, expectedGets) in [
    (false, 1),
    (true, 1),
    (false, 2),
    (false, 3),
  ]) {
    final reconnect = expectedGets > 1;
    test(
      expectedGets == 3
          ? 'rate-limited notification reconnect refreshes tools on the third GET'
          : reconnect
          ? 'reopening a closed notification GET refreshes tools on the same HTTP session'
          : '${legacy ? "legacy SSE" : "Streamable HTTP"} preserves a negotiated session across five direct calls',
      () async {
        const secret = 'synthetic-only-credential';
        final protocol = legacy ? '2024-11-05' : '2025-06-18';
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final dir = Directory.systemTemp.createTempSync('mcp-session');
        addTearDown(() => dir.deleteSync(recursive: true));
        final url = 'http://127.0.0.1:${server.port}/mcp';
        final sources = LocalCapabilities(
          {
            'mcp': {
              'counter': {
                'url': url,
                'secretEnv': ['TOKEN'],
                'headers': {'Authorization': r'Bearer ${TOKEN}'},
              },
            },
          },
          environment: {'TOKEN': secret},
        );
        addTearDown(sources.close);
        final gate = createPolicy(
          PolicyOptions(capabilities: sources.tools),
          Workspace(dir),
          null,
          dir,
          [],
          (_) {},
        );
        var calls = 0, inits = 0, deleted = 0, gets = 0;
        HttpResponse? events;
        final notified = Completer<void>();
        server.listen((req) async {
          final res = req.response;
          expect(req.headers.value('Authorization'), 'Bearer $secret');
          if (req.method == 'GET') {
            gets++;
            if (!legacy)
              expect(req.headers.value('Mcp-Session-Id'), 'session-1');
            if (expectedGets == 3 && gets == 2) {
              res.statusCode = HttpStatus.tooManyRequests;
              res.headers.set(HttpHeaders.retryAfterHeader, '0');
              await res.close();
              return;
            }
            events = res;
            res.headers.contentType = ContentType('text', 'event-stream');
            res.bufferOutput = false;
            res.write(
              legacy
                  ? 'event: endpoint\ndata: /messages?session=1\n\n'
                  : ': connected\n\n',
            );
            await res.flush();
            return;
          }
          if (req.method == 'DELETE') {
            expect(req.headers.value('Mcp-Session-Id'), 'session-1');
            deleted++;
            await res.close();
            return;
          }
          final msg = jsonDecode(await utf8.decoder.bind(req).join()) as Json;
          final method = msg['method'];
          if (legacy && req.uri.path == '/mcp') {
            res.statusCode = 405;
            await res.close();
            return;
          }
          if (legacy) expect(req.uri.toString(), '/messages?session=1');
          if (method == 'initialize') {
            inits++;
            expect(msg['params']['protocolVersion'], '2025-06-18');
            if (!legacy) res.headers.set('Mcp-Session-Id', 'session-1');
          } else {
            expect(req.headers.value('MCP-Protocol-Version'), protocol);
            if (!legacy)
              expect(req.headers.value('Mcp-Session-Id'), 'session-1');
          }
          if (method == 'notifications/initialized') {
            res.statusCode = 202;
            await res.close();
            return;
          }
          final result = switch (method) {
            'initialize' => {
              'protocolVersion': protocol,
              'capabilities': {
                'tools': {'listChanged': true},
              },
            },
            'tools/list' => {
              'tools': [
                {
                  'name': (reconnect ? gets == expectedGets : calls == 5)
                      ? 'finished'
                      : 'count',
                  'inputSchema': {'type': 'object'},
                },
              ],
            },
            'tools/call' => {
              'content': [
                {'type': 'text', 'text': '${++calls} $secret'},
              ],
            },
            _ => throw StateError('Unexpected request'),
          };
          final reply = jsonEncode({
            'jsonrpc': '2.0',
            'id': msg['id'],
            'result': result,
          });
          if (legacy) {
            res.statusCode = 202;
            events!.write('data: $reply\n\n');
            await events!.flush();
          } else if (method == 'tools/call') {
            res.headers.contentType = ContentType('text', 'event-stream');
            res.write('event: message\r\ndata: $reply\r\n\r\n');
          } else {
            res.headers.contentType = ContentType.json;
            res.write(reply);
          }
          if (method == 'tools/call' && calls == 5) {
            if (reconnect) {
              await events!.close();
            } else {
              events!.write(
                'data: {"jsonrpc":"2.0","method":"notifications/tools/list_changed"}\n\n',
              );
              await events!.flush();
            }
            notified.complete();
          }
          await res.close();
        });
        final log = Session.start(dir);
        var turn = 0, approvals = 0;
        await Run(
          policy: gate,
          tools: gate.tools,
          log: log,
          approve: (event) async {
            approvals++;
            return true;
          },
          model: (history, schemas) async {
            if (turn++ == 0) {
              expect(schemas, isNot(contains('mcp__counter__count')));
              return Reply.call('mcp_discover', {'id': 'mcp:counter'});
            }
            if (turn <= 6) {
              expect(schemas, contains('mcp__counter__count'));
              return Reply.call('mcp__counter__count', {
                'authorization': secret,
              });
            }
            return Reply.answer('done');
          },
        ).execute('count');
        expect(inits, 1);
        expect(calls, 5);
        expect(approvals, 6);
        expect(log.file.readAsStringSync(), isNot(contains(secret)));
        await notified.future;
        // Flushing the server socket precedes delivery on the client's GET stream.
        var connected = await gate.connectedTools();
        final deadline = DateTime.now().add(const Duration(seconds: 2));
        while (!connected.containsKey('mcp__counter__finished') &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          connected = await gate.connectedTools();
        }
        expect(connected.keys, ['mcp__counter__finished']);
        expect(gets, expectedGets);
        expect(inits, 1);
        await sources.close();
        expect(deleted, legacy ? 0 : 1);
        await events?.close();
      },
    );
  }

  test(
    'persistent rate limiting stops background GETs and preserves POSTs',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final client = StreamableHttpMcpTransport(
        Uri.parse('http://127.0.0.1:${server.port}'),
        {},
      );
      addTearDown(client.close);
      var gets = 0;
      final exhausted = Completer<void>(), resumed = Completer<void>();
      server.listen((req) async {
        final res = req.response;
        if (req.method == 'GET') {
          gets++;
          expect(req.headers.value('Mcp-Session-Id'), 'limited');
          res.statusCode = gets <= 4
              ? HttpStatus.tooManyRequests
              : HttpStatus.methodNotAllowed;
          res.headers.set(HttpHeaders.retryAfterHeader, '0');
          await res.close();
          if (gets == 4) exhausted.complete();
          if (gets == 5) resumed.complete();
          return;
        }
        if (req.method == 'POST') {
          final msg = jsonDecode(await utf8.decoder.bind(req).join()) as Json;
          if (msg['id'] == null) {
            res.statusCode = HttpStatus.accepted;
          } else {
            res.headers.contentType = ContentType.json;
            if (msg['method'] == 'initialize')
              res.headers.set('Mcp-Session-Id', 'limited');
            res.write(
              jsonEncode({
                'jsonrpc': '2.0',
                'id': msg['id'],
                'result': msg['method'] == 'initialize'
                    ? {
                        'protocolVersion': '2025-06-18',
                        'capabilities': {'tools': {}},
                      }
                    : {'tools': []},
              }),
            );
          }
        }
        await res.close();
      });
      await client.initialize();
      await exhausted.future.timeout(const Duration(seconds: 3));
      // A fourth background retry would fire after 400 ms.
      await Future<void>.delayed(const Duration(milliseconds: 650));
      expect(gets, 4);
      expect(await client.request('tools/list'), {'tools': []});
      await resumed.future.timeout(const Duration(seconds: 3));
      expect(gets, 5);
    },
  );

  test(
    'stdio counter retains state and redacts its bounded stderr tail',
    () async {
      final dir = Directory.systemTemp.createTempSync('stdio-counter');
      addTearDown(() => dir.deleteSync(recursive: true));
      final fixture = File('test/fixtures/mcp_counter.dart').absolute.path;
      final client = await StdioMcpTransport.open(
        Platform.resolvedExecutable,
        [fixture],
        dir.path,
        {'PIN': 'synthetic-pin'},
        ['synthetic-pin'],
      );
      addTearDown(client.close);
      await client.initialize();
      expect(client.protocol, '2025-03-26');
      for (var i = 1; i <= 5; i++) {
        expect((await client.request('tools/call'))['count'], i);
      }
      expect(client.stderrTail, hasLength(16));
      expect(client.stderrTail.last, 'line 19 [redacted]');
    },
  );

  test('discovery reconnects after HTTP session expiry', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var inits = 0, lists = 0;
    server.listen((request) async {
      final res = request.response;
      if (request.method != 'POST') {
        res.statusCode = 405;
        await res.close();
        return;
      }
      final msg = jsonDecode(await utf8.decoder.bind(request).join()) as Json;
      final result = <String, dynamic>{};
      switch (msg['method']) {
        case 'initialize':
          res.headers.set('Mcp-Session-Id', 'session-${++inits}');
          result.addAll({
            'protocolVersion': '2025-06-18',
            'capabilities': {'tools': {}},
          });
        case 'notifications/initialized':
          res.statusCode = 202;
          await res.close();
          return;
        case 'tools/list':
          if (++lists == 1) {
            res.statusCode = 404;
            await res.close();
            return;
          }
          result['tools'] = [];
      }
      res.headers.contentType = ContentType.json;
      res.write(
        jsonEncode({'jsonrpc': '2.0', 'id': msg['id'], 'result': result}),
      );
      await res.close();
    });
    final manager = McpConnectionManager();
    addTearDown(manager.close);
    final result = await manager.use(
      'counter',
      'rev',
      ToolContext(Cancellation(), (_, _) {}),
      () async => StreamableHttpMcpTransport(
        Uri.parse('http://127.0.0.1:${server.port}'),
        {},
      ),
      (c) => c.request('tools/list'),
    );
    expect(result, {'tools': []});
    expect(inits, 2);
  });

  test(
    'normalizes bounded local definitions and validates union semantics',
    () {
      final schema = normalizeMcpSchema({
        'type': 'object',
        r'$defs': {
          'choice': {
            'anyOf': [
              {'const': 'x'},
              {'type': 'null'},
            ],
          },
        },
        'properties': {
          'mode': {r'$ref': r'#/$defs/choice'},
          'number': {
            'oneOf': [
              {'type': 'integer'},
              {'const': 1},
            ],
            'default': 1,
            'format': 'custom',
          },
        },
      });
      expect(schemaErrors(schema, {'mode': null, 'number': 2}), isEmpty);
      expect(schemaErrors(schema, {'mode': 'y', 'number': 1}), hasLength(2));
      expect(schema.toString(), isNot(contains('default')));
      expect(
        () => normalizeMcpSchema({
          'type': 'object',
          'properties': {
            'x': {r'$ref': 'https://invalid'},
          },
        }),
        throwsA(isA<ToolFailure>()),
      );
      expect(
        () => normalizeMcpSchema({
          'type': 'object',
          r'$defs': {
            'x': {r'$ref': r'#/$defs/x'},
          },
          'properties': {
            'x': {r'$ref': r'#/$defs/x'},
          },
        }),
        throwsA(isA<ToolFailure>()),
      );
    },
  );
}
