import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter_agent_harness/harness.dart';
import 'package:flutter_agent_harness/providers/openai_chat.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleDocuments, ExampleStore;
import 'portable_sources_test.dart' show Skills;

class _Paused extends Skills {
  final entered = Completer<void>(), release = Completer<void>();
  bool changed = false;
  @override
  Future<SkillDocument> load(String id) async {
    final item = await super.load(id);
    if (loads == 3) {
      entered.complete();
      await release.future;
    }
    return changed ? SkillDocument(version, [...bytes, 33]) : item;
  }
}

class _Conditional extends Skills implements ConditionalSkillSource {
  int checks = 0;
  @override
  Future<SkillDocument?> loadIfChanged(
    String id,
    String revision,
    String hash,
  ) async {
    checks++;
    if (revision == version && hash == sha256.convert(bytes).toString())
      return null;
    return load(id);
  }
}

class _BlockedRules extends ExampleDocuments {
  final entered = Completer<void>(), release = Completer<void>();
  bool block = false, capture = false;
  @override
  Future<T> transact<T>(
    JournalKey key,
    ({T result, Json? replacement}) Function(Json?) change,
  ) async {
    if (block && key.collection == 'rules') {
      block = false;
      if (capture) {
        final result = await super.transact(key, change);
        entered.complete();
        await release.future;
        return result;
      }
      entered.complete();
      await release.future;
    }
    return super.transact(key, change);
  }
}

void main() {
  late DurableSession session;
  late Rules rules;
  late Json settings;
  setUp(() async {
    final sessions = Sessions(ExampleStore());
    session = DurableSession.stored(
      sessions.session(await sessions.create(workspace: 'test')),
    );
    rules = Rules(ExampleDocuments(), 'test');
    settings = {};
    addTearDown(session.close);
  });
  Future<LocalCapabilities> capabilities({Skills? skills}) async {
    final caps = await LocalCapabilities.load(
      () async => jsonDecode(jsonEncode(settings)) as Json,
      skills: skills,
    );
    addTearDown(caps.close);
    return caps;
  }

  Future<TurnOutcome> run(LocalCapabilities caps, Model model) =>
      session.submit(
        newId(),
        'test',
        model,
        (_) async => true,
        policy: PolicyOptions(
          storedRules: rules,
          permissionMode: 'acceptEdits',
          capabilities: caps.tools,
        ),
      );
  test('unchanged skill only transfers the body once', () async {
    final skills = _Conditional();
    final caps = await capabilities(skills: skills);
    await run(
      caps,
      (h, _) async => h.last['role'] == 'tool'
          ? Reply.answer('done')
          : Reply.call('skill_activate', {'id': 'skills:help'}),
    );
    expect(skills.loads, 1);
    expect(skills.checks, 2);
  });
  test(
    'backend failure escapes the tool loop without exposing diagnostics',
    () async {
      var failRead = false;
      final caps = await LocalCapabilities.load(() {
        if (failRead) throw StateError('private storage diagnostics');
        return {};
      });
      addTearDown(caps.close);
      await expectLater(
        run(caps, (h, _) async {
          failRead = true;
          return Reply.call('capability_discover', {});
        }),
        throwsA(isA<HostFailure>()),
      );
      expect(
        jsonEncode((await session.read()).events),
        isNot(contains('private storage diagnostics')),
      );
    },
  );
  for (final change in ['pin', 'content', 'deny']) {
    test('fresh snapshots during final load reject changed $change', () async {
      final skills = _Paused();
      settings['trustedSkills'] = {
        'help': sha256.convert(skills.bytes).toString(),
      };
      final caps = await capabilities(skills: skills);
      var attempts = 0;
      final result = run(
        caps,
        (history, _) async => attempts++ == 0
            ? Reply.call('skill_activate', {'id': 'skills:help'})
            : Reply.answer('done'),
      );
      await skills.entered.future;
      switch (change) {
        case 'pin':
          settings.clear();
        case 'content':
          skills.changed = true;
        case 'deny':
          await rules.add({
            'effect': 'deny',
            'scope': {'kind': 'any'},
          }, 'deny');
      }
      skills.release.complete();
      await result;
      final end = (await session.read()).events.lastWhere(
        (e) => e['type'] == 'toolFinished',
      )['result'];
      expect(end['trust'], isNull);
      expect(end['instructions'], isNull);
      expect(end['status'], isNot('ok'));
    });
  }
  test(
    'out of order configuration reads across two sessions cannot restore a pin',
    () async {
      final paused = _Paused(), docs = _BlockedRules();
      rules = Rules(docs, 'test');
      settings['trustedSkills'] = {
        'help': sha256.convert(paused.bytes).toString(),
      };
      final oldRead = Completer<void>(), release = Completer<void>();
      bool delay = false;
      final caps = await LocalCapabilities.load(() async {
        final snapshot = jsonDecode(jsonEncode(settings)) as Json;
        if (delay) {
          delay = false;
          oldRead.complete();
          await release.future;
        }
        return snapshot;
      }, skills: paused);
      addTearDown(caps.close);
      final sessions = Sessions(ExampleStore());
      final other = DurableSession.stored(
        sessions.session(await sessions.create(workspace: 'test')),
      );
      addTearDown(other.close);
      final first = run(
        caps,
        (h, _) async => h.last['role'] == 'tool'
            ? Reply.answer('done')
            : Reply.call('skill_activate', {'id': 'skills:help'}),
      );
      await paused.entered.future;
      delay = true;
      final second = other.submit(
        'other',
        'other',
        (_, _) async => Reply.answer('ok'),
        (_) async => false,
        policy: PolicyOptions(capabilities: caps.tools),
      );
      await oldRead.future;
      settings.clear();
      docs.block = true;
      paused.release.complete();
      await docs.entered.future;
      release.complete();
      await second;
      docs.release.complete();
      await first;
      final result = (await session.read()).events.singleWhere(
        (r) => r['type'] == 'toolFinished',
      )['result'];
      expect(result['trust'], isNull);
      expect(result['instructions'], isNull);
    },
  );

  test(
    'revoking a pin while the final rule read waits rejects the content',
    () async {
      final docs = _BlockedRules(), skills = _Paused();
      rules = Rules(docs, 'test');
      settings['trustedSkills'] = {
        'help': sha256.convert(skills.bytes).toString(),
      };
      final caps = await capabilities(skills: skills);
      final submitted = run(
        caps,
        (h, _) async => h.last['role'] == 'tool'
            ? Reply.answer('done')
            : Reply.call('skill_activate', {'id': 'skills:help'}),
      );
      await skills.entered.future;
      docs.block = true;
      skills.release.complete();
      await docs.entered.future;
      settings.clear();
      docs.release.complete();
      await submitted;
      final result = (await session.read()).events.singleWhere(
        (r) => r['type'] == 'toolFinished',
      )['result'];
      expect(result['status'], isNot('ok'));
      expect(result['trust'], isNull);
      expect(result['instructions'], isNull);
    },
  );

  test(
    'sync catalog cannot mix old permissions with a newly configured skill',
    () async {
      final dir = Directory.systemTemp.createTempSync();
      addTearDown(() => dir.deleteSync(recursive: true));
      final files = Workspace(dir);
      final caps = LocalCapabilities(
        {},
        environment: {},
        currentConfiguration: () => settings,
      );
      addTearDown(caps.close);
      final docs = _BlockedRules()
        ..block = true
        ..capture = true;
      final store = Rules(docs, files.root, workspace: files);
      final gate = HarnessPolicy.hosted(
        PolicyOptions(storedRules: store),
        files.root,
        files: files,
      );
      final catalog = caps.catalog(gate);
      await docs.entered.future;
      await store.add({
        'effect': 'deny',
        'tool': 'skill_activate',
        'scope': {'kind': 'any'},
      }, 'new-deny');
      settings['skills'] = {'new': 'new'};
      docs.release.complete();
      await expectLater(
        catalog,
        throwsA(
          isA<ToolFailure>().having(
            (e) => e.reason,
            'reason',
            'capabilityChanged',
          ),
        ),
      );
      expect(await caps.catalog(gate), isEmpty);
    },
  );

  test(
    'public catalog rejects a changed configuration during the rule read',
    () async {
      final dir = Directory.systemTemp.createTempSync();
      addTearDown(() => dir.deleteSync(recursive: true));
      final files = Workspace(dir);
      settings['skills'] = {'help': 'old'};
      final caps = await capabilities();
      final docs = _BlockedRules()..block = true;
      final gate = HarnessPolicy.hosted(
        PolicyOptions(storedRules: Rules(docs, files.root, workspace: files)),
        files.root,
        files: files,
      );
      final catalog = caps.catalog(gate);
      await docs.entered.future;
      settings.clear();
      docs.release.complete();
      await expectLater(
        catalog,
        throwsA(
          isA<ToolFailure>().having(
            (e) => e.reason,
            'reason',
            'capabilityChanged',
          ),
        ),
      );
      expect(await caps.catalog(gate), isEmpty);
    },
  );

  test(
    'async settings select current file skills including after approval',
    () async {
      final dir = Directory.systemTemp.createTempSync();
      addTearDown(() => dir.deleteSync(recursive: true));
      for (final name in ['old', 'new']) {
        File('${dir.path}/$name/SKILL.md')
          ..createSync(recursive: true)
          ..writeAsStringSync(
            '---\nname: help\ndescription: $name\n---\n$name body\n',
          );
      }
      final files = Workspace(dir);
      final caps = await capabilities();
      final sessions = Sessions(ExampleStore());
      final target = DurableSession.stored(
        sessions.session(await sessions.create(workspace: files.root)),
        suppliedWorkspace: dir,
      );
      addTearDown(target.close);
      Future<Json> call({
        bool activate = false,
        String id = 'skills:help',
        void Function()? approve,
      }) async {
        await target.submit(
          newId(),
          'test',
          (history, schemas) async {
            if (history.last['role'] == 'tool') return Reply.answer('done');
            expect(
              schemas.containsKey('skill_activate'),
              settings.containsKey('skills'),
            );
            return activate
                ? Reply.call('skill_activate', {'id': id})
                : Reply.call('capability_discover', {});
          },
          (_) async {
            approve?.call();
            return true;
          },
          policy: PolicyOptions(capabilities: caps.tools),
        );
        return (await target.read()).events.lastWhere(
          (e) => e['type'] == 'toolFinished',
        )['result'];
      }

      expect((await call())['skills'], isEmpty);
      settings['skills'] = {'help': 'old'};
      expect((await call())['skills'].single['description'], 'old');
      expect(
        (await call(activate: true))['instructions'],
        contains('old body'),
      );
      final changed = await call(
        activate: true,
        approve: () => settings['skills'] = {'help': 'new'},
      );
      expect(changed['instructions'], isNull);
      expect((await call())['skills'].single['description'], 'new');
      expect(
        (await call(activate: true))['instructions'],
        contains('new body'),
      );
      settings['skills'] = {'my_skill': 'new'};
      File('${dir.path}/new/SKILL.md').writeAsStringSync(
        '---\nname: my_skill\ndescription: legacy\n---\nworks\n',
      );
      expect((await call())['skills'].single['id'], 'skills:my_skill');
      expect(
        (await call(activate: true, id: 'skills:my_skill'))['instructions'],
        contains('works'),
      );
      settings.clear();
      expect((await call())['skills'], isEmpty);
    },
  );

  for (final mode in [
    'hosted',
    'shared',
    'sync',
    'staticDeny',
    'asyncDeny',
    'aliasChange',
    'invokeChange',
    'firstDeny',
    'firstRemove',
    'refreshDeny',
    'refreshRemove',
  ]) {
    test('live HTTP MCP inventory and final authorization $mode', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final change = mode.endsWith('Change');
      final first = mode.startsWith('first'),
          refresh = mode.startsWith('refresh');
      final publishing = first || refresh;
      final denying = mode.endsWith('Deny') || change || publishing;
      final listener = Completer<HttpResponse>(), seen = Completer<void>();
      final entered = Completer<void>(), release = Completer<void>();
      var block = false;
      final methods = <String>[];
      server.listen((req) async {
        final res = req.response;
        if ((change || refresh) && req.method == 'GET') {
          res.headers.contentType = ContentType('text', 'event-stream');
          res.bufferOutput = false;
          res.write(': ready\n\n');
          await res.flush();
          listener.complete(res);
          return;
        }
        if (req.method != 'POST') {
          res.statusCode = 405;
          await res.close();
          return;
        }
        final msg = jsonDecode(await utf8.decoder.bind(req).join());
        final method = msg['method'];
        if ((change || refresh) && msg['id'] == 'ack') {
          seen.complete();
          res.statusCode = 202;
          await res.close();
          return;
        }
        methods.add(method);
        if (denying &&
            method == 'tools/list' &&
            methods.where((m) => m == 'tools/list').length == (first ? 1 : 2)) {
          if (mode == 'staticDeny' || publishing) {
            entered.complete();
            await release.future;
          } else {
            block = true;
          }
        }
        if (method == 'notifications/initialized') {
          res.statusCode = 202;
          await res.close();
          return;
        }
        final result = switch (method) {
          'initialize' => {
            'protocolVersion': '2025-06-18',
            'capabilities': {'tools': {}},
          },
          'tools/list' => {
            'tools': [
              {
                'name': 'echo',
                'inputSchema': {'type': 'object'},
              },
            ],
          },
          'tools/call' => {
            'content': [
              {'type': 'text', 'text': 'pong'},
            ],
          },
          _ => throw StateError('Unexpected method'),
        };
        res.headers.contentType = ContentType.json;
        res.write(
          jsonEncode({'jsonrpc': '2.0', 'id': msg['id'], 'result': result}),
        );
        await res.close();
      });
      if (denying)
        settings['mcp'] = {
          'local': {'url': 'http://127.0.0.1:${server.port}/mcp'},
        };
      final caps = switch (mode) {
        'sync' => LocalCapabilities(
          {},
          environment: {},
          currentConfiguration: () => jsonDecode(jsonEncode(settings)),
        ),
        'staticDeny' => LocalCapabilities(settings, environment: {}),
        _ => await LocalCapabilities.load(() async {
          if (block) {
            block = false;
            entered.complete();
            await release.future;
          }
          return jsonDecode(jsonEncode(settings)) as Json;
        }),
      };
      addTearDown(caps.close);
      var step = 0;
      final inventories = <Set<String>>[];
      Future<Reply> invoke(
        List<Json> history,
        Map<String, Json> schemas,
      ) async {
        inventories.add(schemas.keys.toSet());
        switch (step++) {
          case 0:
            settings['mcp'] = {
              'local': {'url': 'http://127.0.0.1:${server.port}/mcp'},
            };
            return Reply.call('capability_discover', {});
          case 1:
            return Reply.call('mcp_discover', {'id': 'mcp:local'});
          case 3:
            return Reply.call('mcp__local__echo', {});
          case 4:
            settings.clear();
            return Reply.call('capability_discover', {});
          default:
            return Reply.answer('done');
        }
      }

      Future<void> invalidate() async {
        final events = await listener.future;
        // The unsupported request after the notification acts as a barrier:
        // its error reply proves the client consumed the preceding event.
        events.write(
          'data: {"jsonrpc":"2.0","method":"notifications/tools/list_changed"}\n\n'
          'data: {"jsonrpc":"2.0","method":"probe","id":"ack"}\n\n',
        );
        await events.flush();
        await seen.future.timeout(const Duration(seconds: 3));
      }

      if (mode == 'shared') {
        settings['mcp'] = {
          'local': {'url': 'http://127.0.0.1:${server.port}/mcp'},
        };
        const alias = 'mcp__local__echo';
        final allowed = rules, limited = Rules(ExampleDocuments(), 'test');
        final deny = await limited.add({
          'effect': 'deny',
          'tool': alias,
          'scope': {'kind': 'any'},
        }, 'block');
        Future<void> verify(
          Rules policy, {
          required bool list,
          required bool visible,
        }) async {
          rules = policy;
          final observed = <Set<String>>[];
          await run(caps, (h, schemas) async {
            observed.add(schemas.keys.toSet());
            if (list && h.last['role'] != 'tool')
              return Reply.call('mcp_discover', {'id': 'mcp:local'});
            return Reply.answer('done');
          });
          if (list) {
            final tools =
                (await session.read()).events.lastWhere(
                      (e) => e['type'] == 'toolFinished',
                    )['result']['tools']
                    as List;
            expect(tools, hasLength(visible ? 1 : 0));
          }
          expect(observed.last.contains(alias), visible);
        }

        await verify(allowed, list: true, visible: true);
        await verify(limited, list: true, visible: false);
        await verify(allowed, list: false, visible: true);
        await limited.revoke(deny['ruleId'], 'release');
        await verify(limited, list: false, visible: true);
        expect(methods.where((m) => m == 'tools/list'), hasLength(2));
        expect(methods.where((m) => m == 'initialize'), hasLength(1));
        return;
      }

      if (publishing) {
        Future<Reply> discover(List<Json> h, Map<String, Json> schemas) async {
          inventories.add(schemas.keys.toSet());
          return h.last['role'] == 'tool'
              ? Reply.answer('done')
              : Reply.call('mcp_discover', {'id': 'mcp:local'});
        }

        if (refresh) {
          await run(caps, discover);
          expect(inventories.last, contains('mcp__local__echo'));
          await invalidate();
        }
        final submitted = run(
          caps,
          refresh
              ? (h, schemas) async {
                  inventories.add(schemas.keys.toSet());
                  return Reply.answer('done');
                }
              : discover,
        );
        await entered.future.timeout(const Duration(seconds: 5));
        if (mode.endsWith('Remove')) {
          settings.clear();
        } else {
          await rules.add({
            'tool': 'mcp_discover',
            'effect': 'deny',
            'scope': {'kind': 'any'},
          }, 'deny');
        }
        release.complete();
        await submitted;
        if (first) {
          final result = (await session.read()).events.lastWhere(
            (e) => e['type'] == 'toolFinished',
          )['result'];
          expect(result['tools'], isNull);
          expect(result['status'], isNot('ok'));
        }
        expect(inventories.last, isNot(contains('mcp__local__echo')));
        if (mode.endsWith('Remove'))
          expect(inventories.last, isNot(contains('mcp_discover')));
        expect(methods, isNot(contains('tools/call')));
        return;
      }
      if (denying) {
        var index = 0;
        final submitted = run(
          caps,
          (h, _) async => switch (index++) {
            0 => Reply.call('mcp_discover', {'id': 'mcp:local'}),
            1 when mode == 'invokeChange' => Reply.call('mcp_invoke', {
              'id': 'mcp:local:echo',
              'revision': h.last['result']['tools'].single['revision'],
              'arguments': <String, dynamic>{},
            }),
            1 => Reply.call('mcp__local__echo', {}),
            _ => Reply.answer('done'),
          },
        );
        await entered.future;
        if (change) {
          await invalidate();
        } else
          await rules.add({
            'tool': 'mcp_invoke',
            'effect': 'deny',
            'scope': {'kind': 'any'},
          }, 'deny');
        release.complete();
        await submitted;
        expect(
          methods.where((m) => m == 'tools/list').length,
          greaterThanOrEqualTo(2),
        );
        expect(methods, isNot(contains('tools/call')));
        return;
      }
      await run(caps, invoke);
      await run(caps, invoke);
      final discovery = (await session.read()).events.lastWhere(
        (e) => e['type'] == 'toolFinished',
      )['result'];
      expect(discovery['mcp'], isEmpty);
      expect(
        (discovery['host'] as List).map((r) => r['id']),
        isNot(contains('mcp__local__echo')),
      );
      expect(inventories, hasLength(6));
      expect(inventories.first, isNot(contains('mcp_discover')));
      expect(inventories[1], containsAll(['mcp_discover', 'mcp_invoke']));
      for (final i in [2, 3, 4]) {
        expect(inventories[i], contains('mcp__local__echo'));
      }
      expect(inventories.last.where((name) => name.startsWith('mcp')), isEmpty);
      expect(methods.where((m) => m == 'initialize'), hasLength(1));
      expect(methods, containsAllInOrder(['tools/list', 'tools/call']));
      expect(methods.where((m) => m == 'tools/call'), hasLength(1));
    });
  }
  test('stdio is unavailable without a host command runner', () async {
    settings['mcp'] = {
      'local': {'command': 'fixture'},
    };
    final caps = await capabilities();
    await run(
      caps,
      (history, _) async => history.last['role'] == 'tool'
          ? Reply.answer('ok')
          : Reply.call('capability_discover', {}),
    );
    final result = (await session.read()).events.lastWhere(
      (r) => r['type'] == 'toolFinished',
    )['result'];
    expect(result['mcp'].single['status'], 'unavailable');
  });
  test('model defaults construct a real wire request', () async {
    final p = await ModelProfile.load(
      () => {'model': 'fixture'},
      instructions: () => 'intro',
      projectMemory: () => 'note',
    );
    final requests = <Json>[];
    final client = p.build(
      OpenAiChatClient.new,
      apiKey: 'fixture',
      transport: (path, headers, body, stream, cancel) async* {
        requests.add({'path': path, 'stream': stream, ...body});
        yield {
          'choices': [
            {
              'message': {'content': 'ok'},
              'finish_reason': 'stop',
            },
          ],
        };
      },
    );
    final result = await session.submit(
      'request',
      'hello',
      null,
      (_) async => false,
      client: client,
    );
    expect(result.answer, 'ok');
    expect(requests.single['path'], 'chat/completions');
    expect(requests.single['stream'], false);
    expect(requests.single['model'], 'fixture');
    expect(requests.single['messages'].first['content'], p.instructions);
    for (final bad in <Json>[
      {},
      {'model': ''},
      {'model': 'a', 'stream': 1},
      {'model': 'a', 'maxOutputTokens': -1},
      {'model': 'a', 'baseUrl': 'invalid'},
    ]) {
      await expectLater(ModelProfile.load(() => bad), throwsFormatException);
    }
    await expectLater(
      ModelProfile.load(() => {'model': 'a'}, projectMemory: () => 'x' * 65537),
      throwsFormatException,
    );
  });
}
