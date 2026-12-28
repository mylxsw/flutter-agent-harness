import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/runtime.dart' show Json;
import 'package:harness_cli/harness_cli.dart';
import 'package:harness_cli/src/app/args.dart';
import 'package:harness_cli/src/app/providers.dart' show providers;
import 'package:harness_cli/src/app/exec_command.dart' show ExecView;
import 'package:flutter_agent_harness/session.dart'
    show SessionStore, SessionWriter;
import 'package:test/test.dart';

import 'support/cli_terminal.dart';

final class _Client {
  _Client(
    this.root,
    this.workspace, {
    bool configured = true,
    Map<String, String> environment = const {},
  }) {
    final host = HarnessHost(
      terminal,
      Platform.operatingSystem,
      environment,
      root,
    );
    process = Harness(host)
        .run([
          'acp',
          '--store',
          '${root.path}/store',
          '--config',
          '${root.path}/config.json',
          '--no-sandbox',
          if (configured) ...['--model', 'scripted:test'],
        ])
        .whenComplete(frames.close);
  }

  final Directory root, workspace;
  final terminal = _WireTerminal();
  StreamController<Json> get frames => terminal.frames;
  late final _output = StreamIterator(frames.stream);
  late final Future<int> process;
  final updates = <Json>[];
  int _id = 0;

  void raw(String line) => terminal.input.add(line);
  void send(Json message) => raw(jsonEncode({'jsonrpc': '2.0', ...message}));

  int request(String method, [Json params = const {}]) {
    final id = ++_id;
    send({'id': id, 'method': method, 'params': params});
    return id;
  }

  void notify(String method, Json params) =>
      send({'method': method, 'params': params});

  Future<Json> next(bool Function(Json) matches) async {
    while (await _output.moveNext().timeout(const Duration(seconds: 8))) {
      final frame = _output.current;
      if (frame['method'] == 'session/update') {
        updates.add(frame['params']['update'] as Json);
      }
      if (matches(frame)) return frame;
    }
    throw StateError('ACP stopped before returning the expected frame.');
  }

  Future<Json> reply(Object? id) =>
      next((row) => row['id'] == id && row['method'] == null);
  Future<Json> call(String method, [Json params = const {}]) =>
      reply(request(method, params));

  Future<Json> initialize() async =>
      (await call('initialize', {'protocolVersion': 2}))['result'] as Json;
  Json get workspaceParams => {
    'cwd': workspace.absolute.path,
    'mcpServers': [],
  };
  Future<String> open() async =>
      (await call('session/new', workspaceParams))['result']['sessionId']
          as String;
  int prompt(String sessionId, String text) => request('session/prompt', {
    'sessionId': sessionId,
    'prompt': [
      {'type': 'text', 'text': text},
    ],
  });
  Future<Json> permission() =>
      next((row) => row['method'] == 'session/request_permission');

  Future<void> close() async {
    unawaited(terminal.input.close());
    await _output.cancel();
    expect(await process.timeout(const Duration(seconds: 8)), 0);
  }
}

final class _WireTerminal extends TestTerminal {
  _WireTerminal() : super([]);
  final frames = StreamController<Json>();
  @override
  void write(String text) {
    expect(text.endsWith('\n'), isTrue);
    frames.add(jsonDecode(text) as Json);
  }
}

void main() {
  late Directory root, workspace;
  late _Client client;
  setUp(() {
    root = Directory.systemTemp.createTempSync('harness-acp');
    workspace = Directory('${root.path}/workspace')..createSync();
  });
  tearDown(() => root.deleteSync(recursive: true));

  void start({
    bool configured = true,
    Map<String, String> environment = const {},
  }) {
    client = _Client(
      root,
      workspace,
      configured: configured,
      environment: environment,
    );
    addTearDown(client.close);
  }

  test('validates envelopes, versions and notifications', () async {
    start();
    for (final (wire, code, id) in [
      ('{', -32700, null),
      ('[]', -32600, null),
      ('42', -32600, null),
      ('{"id":"bad","method":"initialize"}', -32600, 'bad'),
      ('{"jsonrpc":"2.0","id":null,"method":"initialize"}', -32600, null),
      ('{"jsonrpc":"2.0","id":[],"method":"initialize"}', -32600, null),
      ('{"jsonrpc":"2.0","id":1,"method":false}', -32600, 1),
    ]) {
      client.raw(wire);
      expect((await client.reply(id))['error']['code'], code);
    }
    expect(
      (await client.call('initialize', {
        'protocolVersion': 0,
      }))['error']['code'],
      -32602,
    );
    client.notify('does/not_exist', {});
    final init = await client.initialize();
    expect(init['protocolVersion'], 1);
    expect(init['agentCapabilities']['loadSession'], isTrue);
    expect(init['agentCapabilities']['mcpCapabilities'], {
      'http': false,
      'sse': false,
    });
    expect((await client.call('does/not_exist'))['error']['code'], -32601);
    expect(
      (await client.call('session/new', {'cwd': '.'}))['error']['code'],
      -32602,
    );
    for (final servers in [
      42,
      [null],
      [42],
    ]) {
      expect(
        (await client.call('session/new', {
          ...client.workspaceParams,
          'mcpServers': servers,
        }))['error']['code'],
        -32602,
      );
    }
  });

  test('accepts nullable fields and advertises session close', () async {
    start();
    final init = await client.call('initialize', {
      'protocolVersion': 1,
      'clientCapabilities': null,
      'clientInfo': null,
    });
    expect(init['result']['agentCapabilities']['sessionCapabilities'], {
      'list': {},
      'close': {},
    });
    final created = await client.call('session/new', {
      ...client.workspaceParams,
      'mcpServers': null,
    });
    final id = created['result']['sessionId'];
    final request = client.request('session/list');
    expect(
      (await client.reply(request))['result']['sessions'].single['sessionId'],
      id,
    );
    client.send({
      'id': 'null-params',
      'method': 'session/list',
      'params': null,
    });
    expect(
      (await client.reply(
        'null-params',
      ))['result']['sessions'].single['sessionId'],
      id,
    );
    final listed = await client.call('session/list', {
      'cwd': null,
      'cursor': null,
    });
    expect(listed['result']['sessions'].single['sessionId'], id);
    for (final params in [
      {'cursor': 'unknown'},
      {'cursor': 5},
      {'cwd': false},
    ]) {
      expect(
        (await client.call('session/list', params))['error']['code'],
        -32602,
      );
    }
    final closed = await client.call('session/close', {'sessionId': id});
    expect(closed['result'], {});
    final loaded = await client.call('session/load', {
      ...client.workspaceParams,
      'sessionId': id,
      'mcpServers': null,
    });
    expect(loaded['result']['modes'], isNotNull);
  });

  test('ignores client MCP servers for new and loaded sessions', () async {
    start();
    await client.initialize();
    final marker = File('${workspace.path}/client-mcp-started');
    final params = {
      ...client.workspaceParams,
      'mcpServers': [
        {
          'name': 'client',
          'command': '/usr/bin/touch',
          'args': [marker.path],
          'env': [],
        },
      ],
    };
    final opened = await client.call('session/new', params);
    final id = opened['result']['sessionId'];
    expect(
      (await client.call('session/close', {'sessionId': id}))['result'],
      {},
    );
    final loaded = await client.call('session/load', {
      ...params,
      'sessionId': id,
    });
    expect(loaded['result']['modes'], isNotNull);
    expect(
      (await client.reply(client.prompt(id as String, 'stream 1')))['result'],
      {'stopReason': 'end_turn'},
    );
    expect(marker.existsSync(), isFalse);
    expect(
      client.terminal.errors.where(
        (line) => line.contains('Ignoring client-supplied MCP servers'),
      ),
      hasLength(2),
    );
  });

  test('reports a missing model as a configuration error', () async {
    start(configured: false);
    await client.initialize();
    expect(
      (await client.call(
        'session/new',
        client.workspaceParams,
      ))['error']['code'],
      -32000,
    );
  });

  test(
    'ACP replay and exec close an aborted attempt without a result',
    () async {
      start();
      await client.initialize();
      final id = await client.open();
      await client.call('session/close', {'sessionId': id});
      final dir = SessionStore(Directory('${root.path}/store')).resolveId(id);
      final writer = await SessionWriter.open(dir);
      final terminal = TestTerminal([]);
      final exec = ExecView(terminal, json: true);
      try {
        for (final type in [
          'toolStarted',
          'toolAttemptAborted',
          'toolProposed',
          'toolStarted',
          'toolFinished',
        ]) {
          final row = <String, dynamic>{
            'type': type,
            if (type == 'toolFinished') 'result': {'status': 'ok'},
            'runId': 'turn',
            'toolCallId': 'call',
            'name': 'write_file',
            if (type == 'toolAttemptAborted') 'reason': 'deadline',
          };
          writer.record(row);
          exec.event(row);
        }
      } finally {
        writer.close();
      }
      final events = terminal.writes.map(jsonDecode);
      expect(events.map((e) => e['type']), [
        'tool_started',
        'tool_finished',
        'tool_started',
        'tool_finished',
      ]);
      expect(events.elementAt(1)['status'], 'skipped');
      expect(events.last['status'], 'ok');
      await client.call('session/load', {
        'sessionId': id,
        ...client.workspaceParams,
      });
      expect(
        client.updates
            .where((u) => u['toolCallId'] == 'call')
            .map((u) => u['status']),
        ['in_progress', 'failed', 'pending', 'in_progress', 'completed'],
      );
    },
  );

  test(
    'streams once, changes modes, lists and replays a durable session',
    () async {
      start();
      await client.initialize();
      final id = await client.open();
      final selection = await client.call('session/set_config_option', {
        'sessionId': id,
        'configId': 'mode',
        'value': 'acceptEdits',
      });
      expect(
        selection['result']['configOptions'][0]['currentValue'],
        'acceptEdits',
      );
      expect(
        client.updates.map((update) => update['sessionUpdate']),
        containsAllInOrder(['current_mode_update', 'config_option_update']),
      );
      expect(
        (await client.call('session/set_mode', {
          'sessionId': id,
          'modeId': 'invalid',
        }))['error']['code'],
        -32602,
      );
      final prompt = client.prompt(id, 'stream 3');
      expect((await client.reply(prompt))['result'], {
        'stopReason': 'end_turn',
      });
      List<dynamic> answerChunks() => client.updates
          .where((update) => update['sessionUpdate'] == 'agent_message_chunk')
          .map((update) => update['content']['text'])
          .toList();
      expect(
        client.updates.map((row) => row['sessionUpdate']),
        isNot(contains('user_message_chunk')),
      );
      expect(answerChunks(), ['chunk 1 ', 'chunk 2 ', 'chunk 3']);
      final list = await client.call('session/list', {'cwd': workspace.path});
      expect(list['result']['sessions'].single['sessionId'], id);
      expect(list['result']['sessions'].single['title'], 'stream 3');
      expect(
        (await client.call('session/close', {'sessionId': id}))['result'],
        {},
      );
      final mismatched = await client.call('session/load', {
        'sessionId': id,
        'cwd': root.path,
      });
      expect(mismatched['error']['code'], -32002);
      client.updates.clear();
      final load = await client.call('session/load', {
        'sessionId': id,
        ...client.workspaceParams,
      });
      expect(load['result']['configOptions'], hasLength(2));
      expect(answerChunks(), ['chunk 1 chunk 2 chunk 3']);
      expect(client.updates.first['sessionUpdate'], 'user_message_chunk');
    },
  );

  test(
    'handles approvals, busy prompts, cancellation and persistent grants',
    () async {
      start();
      await client.initialize();
      final id = await client.open();
      final path = File('${workspace.path}/proof.txt');
      final pending = client.prompt(id, 'write proof.txt approved');
      final approval = await client.permission();
      expect(approval['params']['toolCall']['status'], 'pending');
      expect(client.updates.last['status'], 'pending');
      expect(
        approval['params']['toolCall']['locations'].single['path'],
        '${workspace.resolveSymbolicLinksSync()}/proof.txt',
      );
      expect(
        (await client.reply(client.prompt(id, 'stream 1')))['error']['code'],
        -32602,
      );
      expect(path.existsSync(), isFalse);
      client.send({
        'id': approval['id'],
        'result': {
          'outcome': {'outcome': 'selected', 'optionId': 'allow_always'},
        },
      });
      expect((await client.reply(pending))['result'], {
        'stopReason': 'end_turn',
      });
      expect(path.readAsStringSync(), 'approved');
      path.deleteSync();
      expect(
        (await client.reply(
          client.prompt(id, 'write proof.txt remembered'),
        ))['result'],
        {'stopReason': 'end_turn'},
      );
      expect(path.readAsStringSync(), 'remembered');

      final cancelled = client.prompt(id, 'write forbidden.txt cancelled');
      final second = await client.permission();
      expect(second['id'], isNot(approval['id']));
      client.notify('session/cancel', {'sessionId': id});
      expect((await client.reply(cancelled))['result'], {
        'stopReason': 'cancelled',
      });
      expect(File('${workspace.path}/forbidden.txt').existsSync(), isFalse);
    },
  );

  test('rejects malformed images and accepts mixed content', () async {
    start();
    await client.initialize();
    final id = await client.open();
    Future<Json> prompt(List<Json> blocks) =>
        client.call('session/prompt', {'sessionId': id, 'prompt': blocks});
    expect(
      (await prompt([
        {'type': 'image', 'mimeType': 'image/png', 'data': '!'},
      ]))['error']['code'],
      -32602,
    );
    expect(
      (await prompt([
        {'type': 'text', 'text': 'stream 1'},
        {
          'type': 'image',
          'mimeType': 'image/png',
          'data':
              'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a40kAAAAASUVORK5CYII=',
        },
        {'type': 'resource_link', 'name': 'Guide', 'uri': 'file:///guide.md'},
        {
          'type': 'resource',
          'resource': {'uri': 'file:///notes.md', 'text': 'Notes'},
        },
      ]))['result'],
      {'stopReason': 'end_turn'},
    );
  });

  void configureModel() {
    File('${root.path}/config.json').writeAsStringSync(
      jsonEncode({
        'schemaVersion': 2,
        'connections': {
          'test': {
            'protocol': providers.keys.first,
            'baseUrl': 'https://example.invalid/v1',
            'apiKeyEnv': 'HARNESS_TEST_KEY',
            'models': ['sample'],
          },
        },
        'aliases': {
          'sample': {'model': 'test/sample'},
        },
        'defaultModel': 'sample',
      }),
    );
  }

  test('reports a missing model API key', () async {
    configureModel();
    start(configured: false);
    await client.initialize();
    final result = await client.call('session/new', client.workspaceParams);
    expect(result['error']['code'], -32000);
    expect(result['error']['message'], contains('API key required'));
  });

  test(
    'redacts a credential split across chunks and from permission previews',
    () async {
      const secret = 'chunk 1 chunk 2';
      configureModel();
      start(environment: {'HARNESS_TEST_KEY': secret});
      await client.initialize();
      final id = await client.open();
      final prompt = client.prompt(id, 'stream 3');
      expect((await client.reply(prompt))['result'], {
        'stopReason': 'end_turn',
      });
      final text = client.updates
          .where((row) => row['sessionUpdate'] == 'agent_message_chunk')
          .map((row) => row['content']['text'])
          .join();
      expect(text, '[redacted] chunk 3');

      final write = client.prompt(id, 'write private.txt before $secret after');
      final approval = await client.permission();
      final preview =
          approval['params']['toolCall']['content'].single['content']['text']
              as String;
      expect(preview, contains('+before [redacted] after'));
      expect(jsonEncode(approval), isNot(contains(secret)));
      expect(jsonEncode(client.updates), isNot(contains(secret)));
      client.send({
        'id': approval['id'],
        'result': {
          'outcome': {'outcome': 'cancelled'},
        },
      });
      expect((await client.reply(write))['result'], {
        'stopReason': 'cancelled',
      });
      final selected = await client.call('session/set_config_option', {
        'sessionId': id,
        'configId': 'model',
        'value': 'sample',
      });
      expect(selected['result']['configOptions'][1]['currentValue'], 'sample');
      expect(client.updates.last['sessionUpdate'], 'config_option_update');
    },
  );

  test('tool updates retain redacted stdout and stderr', () async {
    if (Platform.isWindows) return;
    const secret = 'test-acp-private-value';
    configureModel();
    start(environment: {'HARNESS_TEST_KEY': secret});
    File('${workspace.path}/out.txt').writeAsStringSync(
      'before $secret after\nhttps://user:pass@example.invalid/?api_key=sample-key&debug=1\n',
    );
    File('${workspace.path}/err.txt').writeAsStringSync(
      'Authorization: Bearer sample-bearer\nlast stderr line\n',
    );
    await client.initialize();
    final id = await client.open();
    final prompt = client.prompt(id, 'shell cat out.txt; cat err.txt >&2');
    final approval = await client.permission();
    client.send({
      'id': approval['id'],
      'result': {
        'outcome': {'outcome': 'selected', 'optionId': 'allow_once'},
      },
    });
    expect((await client.reply(prompt))['result'], {'stopReason': 'end_turn'});
    final tool = client.updates.singleWhere(
      (row) =>
          row['sessionUpdate'] == 'tool_call_update' &&
          row['status'] == 'completed',
    );
    final text = tool['content'].single['content']['text'];
    expect(
      text,
      'before [redacted] after\n'
      'https://[redacted]@example.invalid/?api_key=[redacted]&debug=1\n'
      'Authorization: Bearer [redacted]\nlast stderr line',
    );
    final serialized = jsonEncode(client.updates);
    for (final credential in [
      secret,
      'user:pass',
      'sample-key',
      'sample-bearer',
    ]) {
      expect(serialized, isNot(contains(credential)));
    }
  });

  test('EOF cancels an outstanding permission', () async {
    start();
    await client.initialize();
    final id = await client.open();
    final pending = client.prompt(id, 'write cancelled.txt content');
    await client.permission();
    unawaited(client.terminal.input.close());
    expect((await client.reply(pending))['result'], {
      'stopReason': 'cancelled',
    });
    expect(File('${workspace.path}/cancelled.txt').existsSync(), isFalse);
  });

  test('CLI help and invalid ACP flags finish before reading stdin', () async {
    final terminal = TestTerminal([]);
    final app = Harness(
      HarnessHost(terminal, Platform.operatingSystem, {}, root),
    );
    expect(await app.run(['--help']), 0);
    expect(terminal.writes.join(), contains('harness acp'));
    terminal.writes.clear();
    for (final args in [
      ['acp', '--plain'],
      ['acp', '--sandbox', '--no-sandbox'],
      ['acp', '--model=scripted:test', '--profile=example'],
      ['acp', '--permission-mode=bad'],
      ['acp', '--image=example'],
      ['acp', '-p'],
    ]) {
      expect(await app.run(args), 1);
    }
    expect(terminal.writes, isEmpty);
    expect(terminal.errors, hasLength(6));
    const durableId = '0123456789abcdef0123456789abcdef';
    expect(parseArgs(['--resume', durableId]).flags, {'--session': durableId});
    expect(parseArgs(['--resume']).flags, {'--resume': 'true'});
    expect(
      parseArgs(['acp', '--model=scripted:test']).flags['--model'],
      'scripted:test',
    );
  });
}
