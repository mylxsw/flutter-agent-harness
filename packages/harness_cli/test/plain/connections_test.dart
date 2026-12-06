import 'dart:convert';
import 'dart:io';
import 'package:harness_cli/harness_cli.dart';
import 'package:harness_cli/src/app/catalog.dart';
import 'package:harness_cli/src/app/config.dart';
import 'package:harness_cli/src/app/init.dart';
import 'package:harness_cli/src/app/providers.dart';
import 'package:test/test.dart';
import '../../tool/model_fixture.dart';
import '../support/cli_terminal.dart';

/// Most flows here talk to the fixture's OpenAI-style endpoints; a build
/// without that adapter skips them.
final skipOpenAi = providers.containsKey('openai')
    ? false
    : 'needs the OpenAI adapter';
void openaiTest(String name, dynamic Function() body, {Object? skip}) =>
    test(name, body, skip: skipOpenAi == false ? skip : skipOpenAi);

void main() {
  late ModelFixture fx;
  late Directory root, work;
  late File config;
  setUp(() async {
    fx = await ModelFixture.start();
    root = Directory.systemTemp.createTempSync();
    work = Directory('${root.path}/work')..createSync();
    config = File('${root.path}/config.json');
  });
  tearDown(() async {
    await fx.close();
    root.deleteSync(recursive: true);
  });

  Map<String, String> envWith([Map<String, String> extra = const {}]) => {
    'HARNESS_CONFIG': config.path,
    'HARNESS_STORE': '${root.path}/store',
    'LANG': 'en_US.UTF-8',
    // Never sent anywhere: no connection in these tests uses it.
    'OPENAI_API_KEY': 'official-openai-key',
    ...extra,
  };

  Future<TestTerminal> drive(
    List<String> args,
    List<(String, String)> steps, {
    Map<String, String> env = const {},
    int code = 0,
  }) async {
    final terminal = TestTerminal(steps.toList());
    final result = await Harness(
      HarnessHost(terminal, Platform.operatingSystem, envWith(env), work),
    ).run(args);
    expect(
      result,
      code,
      reason: [...terminal.writes, ...terminal.errors].join(),
    );
    expect(terminal.steps, isEmpty, reason: terminal.writes.join());
    return terminal;
  }

  Settings settings([Map<String, String> env = const {}]) => Settings(
    HarnessHost(TestTerminal([]), Platform.operatingSystem, envWith(env), work),
    {},
  );

  Connection conn(
    String path, {
    String protocol = 'openai',
    String? variable = 'KEY',
  }) => Connection(
    name: 'fixture',
    protocol: protocol,
    baseUrl: fx.url(path),
    apiKeyEnv: variable,
    stream: false,
  );

  group('discovery', () {
    test(
      'an OpenAI-style gateway reports metadata; non-chat models are hidden',
      () async {
        final d = await discover(conn('/gw/v1'), 'gw-key');
        expect(d.status, 'ok');
        expect(d.models.map((m) => m.id), [
          'acme/coder-large',
          'acme/coder-small',
        ]);
        expect(d.hidden, 2);
        // The rest of the list is kept, each with why it is filtered.
        expect(
          {for (final m in d.others) m.id: m.hidden},
          {'acme/chat-notools': 'tools', 'text-embedding-3-small': 'chat'},
        );
        final large = d.models.first;
        expect(large.contextWindow, 262144);
        expect(large.maxOutputTokens, 65536);
        expect(large.inputPrice, closeTo(0.22, 1e-9));
        expect(large.outputPrice, closeTo(0.95, 1e-9));
        expect(large.name, 'Acme Coder Large');
        expect(d.models.last.name, isNull);
        expect(fx.requests.single['authorization'], 'Bearer gw-key');
      },
    );
    test('a base URL without /v1 is tried with it and normalized', () async {
      final d = await discover(conn('/plain'), 'gw-key');
      expect(d.status, 'ok');
      expect(d.baseUrl, fx.url('/plain/v1'));
      expect(d.attempts, hasLength(2));
      expect(d.attempts.first, endsWith('/plain/models → 404'));
    });
    test('each failure is told apart', () async {
      Future<String> status(String path, [String key = 'gw-key']) async =>
          (await discover(conn(path), key)).status;
      expect(await status('/nolist/v1', 'corp-key'), 'unsupported');
      expect(await status('/nolist', 'corp-key'), 'unsupported');
      expect(await status('/forbid/v1'), 'forbidden');
      expect(await status('/busy/v1'), 'unavailable');
      expect(await status('/html/v1'), 'unsupported');
      expect(await status('/empty/v1'), 'empty');
      expect(await status('/gw/v1', 'wrong-key'), 'auth');
      final closed = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = closed.port;
      await closed.close();
      final offline = await discover(
        Connection(
          name: 'gone',
          protocol: 'openai',
          baseUrl: 'http://127.0.0.1:$port/v1',
          apiKeyEnv: 'KEY',
          stream: false,
        ),
        'gw-key',
      );
      expect(offline.status, 'offline');
    });
    test(
      'redirects are not followed, so a key never reaches another URL',
      () async {
        final d = await discover(conn('/redirect/v1'), 'gw-key');
        expect(d.status, 'unsupported');
        expect(fx.requests, hasLength(1));
      },
    );
    test(
      'Anthropic lists page through and report no invented limits',
      () async {
        final d = await discover(
          conn('/anthropic', protocol: 'anthropic'),
          'an-key',
        );
        expect(d.status, 'ok');
        expect(d.models.map((m) => m.id), ['claude-a-1', 'claude-b-1']);
        expect(d.models.first.name, 'Claude A');
        expect(d.models.first.contextWindow, isNull);
        expect(d.models.first.inputPrice, isNull);
        expect(fx.requests, hasLength(2));
        expect(fx.requests.last['query'], contains('after_id=claude-a-1'));
        expect(fx.requests.map((r) => r['x-api-key']), everyElement('an-key'));
        expect(
          fx.requests.map((r) => r['authorization']),
          everyElement(isNull),
        );
      },
    );
    test('Gemini keeps generateContent models and its token limits', () async {
      final d = await discover(conn('/gemini', protocol: 'gemini'), 'ge-key');
      expect(d.models.map((m) => m.id), ['gemini-x']);
      expect(d.models.single.contextWindow, 1048576);
      expect(d.hidden, 1);
      expect(fx.requests.single['x-goog-api-key'], 'ge-key');
      expect(fx.requests.single['query'], isNot(contains('ge-key')));
    });
    test(
      'a wrong Gemini key (HTTP 400) is an auth failure, not "no list"',
      () async {
        final d = await discover(conn('/gemini', protocol: 'gemini'), 'wrong');
        expect(d.status, 'auth');
      },
    );
  });

  openaiTest(
    'a cached list survives going offline and is dropped when the endpoint changes',
    () async {
      config.writeAsStringSync(
        jsonEncode({
          'schemaVersion': 2,
          'connections': {
            'gw': {
              'protocol': 'openai',
              'baseUrl': fx.url('/gw/v1'),
              'apiKeyEnv': 'GW_TOKEN',
            },
          },
        }),
      );
      final s = settings({'GW_TOKEN': 'gw-key'});
      final catalog = Catalog(s);
      final gw = catalog.connection('gw')!;
      expect((await catalog.refresh(gw)).status, 'ok');
      expect(
        File('${root.path}/store/models-cache.json').readAsStringSync(),
        isNot(contains('gw-key')),
      );
      final offline = Catalog(
        s,
        get: (_, _) async => throw const SocketException('down'),
      );
      expect((await offline.refresh(gw)).status, 'offline');
      expect(offline.models(gw).map((m) => m.info.id), [
        'acme/coder-large',
        'acme/coder-small',
      ]);
      expect(offline.cache.entry(gw)!['status'], 'offline');
      s.connections['gw']['apiKeyEnv'] = 'OTHER_TOKEN';
      expect(Catalog(s).models(Catalog(s).connection('gw')!), isEmpty);
    },
  );

  openaiTest(
    'a key echoed in model metadata never reaches the cache or models --json',
    () async {
      const key = ModelFixture.echoKey;
      final env = {'ECHO_TOKEN': key};
      var t = await drive(
        [
          'connect',
          'add',
          'echo',
          '--base-url',
          fx.url('/echo/v1'),
          '--key-env',
          'ECHO_TOKEN',
        ],
        [],
        env: env,
      );
      expect(t.writes.join(), contains('Models: ok (1 models, 2 hidden)'));
      final cache = File('${root.path}/store/models-cache.json');
      final text = cache.readAsStringSync();
      expect(text, isNot(contains(key)));
      // The filtered part of the list is kept, and scrubbed as well.
      final saved = jsonDecode(text)['connections']['echo'];
      expect(saved['models'].single['name'], 'Echo for [redacted]');
      expect(
        [for (final m in saved['others']) m['id']],
        ['acme/notools-[redacted]', 'text-embedding-echo'],
      );
      t = await drive(['models', '--json'], [], env: env);
      expect(t.writes.join(), isNot(contains(key)));
      expect(t.writes.join(), contains('acme/echo'));
      // A recorded check is written through the same scrubbing.
      final catalog = Catalog(settings(env));
      catalog.cache.check(catalog.connection('echo')!, 'acme/echo', ok: true);
      expect(cache.readAsStringSync(), isNot(contains(key)));
      expect(
        catalog
            .models(catalog.connection('echo')!, all: true)
            .map((m) => '${m.info.id} ${m.info.name}'),
        everyElement(isNot(contains(key))),
      );
    },
  );

  openaiTest(
    'misleading credentials and endpoint variables are ignored',
    () async {
      final env = {
        'OPENAI_API_KEY': 'bogus-generic',
        'OPENAI_BASE_URL': fx.url('/gw/v1'),
        'OPENROUTER_API_KEY': 'bogus-gateway',
        'UNRELATED_TOKEN': 'bogus-other',
      };
      await drive([], [], env: env, code: 1);
      final t = await drive(
        ['init'],
        [('Choose [', '<EOF>')],
        env: env,
        code: 1,
      );
      expect(
        t.writes.join(),
        isNot(matches(r'API_KEY|TOKEN|Key found|openrouter|bogus')),
      );
      expect(fx.requests, isEmpty);
      expect(config.existsSync(), isFalse);
    },
  );

  openaiTest(
    'an old cache holding a known key is cleaned before its first offline read',
    () async {
      const key = ModelFixture.echoKey;
      config.writeAsStringSync(
        jsonEncode({
          'schemaVersion': 2,
          'connections': {
            'echo': {
              'protocol': 'openai',
              'baseUrl': fx.url('/echo/v1'),
              'apiKeyEnv': 'ECHO_TOKEN',
            },
          },
        }),
      );
      final s = settings({'ECHO_TOKEN': key});
      final echo = Catalog(s).connection('echo')!;
      final file = File('${root.path}/store/models-cache.json')
        ..parent.createSync(recursive: true);
      final other = {
        'fingerprint': 'openai http://127.0.0.1:1/v1 OTHER_TOKEN',
        'status': 'ok',
        'models': [
          {'id': 'safe/model', 'contextWindow': 8192},
        ],
      };
      // As an older harness wrote it, before the cache was scrubbed.
      file.writeAsStringSync(
        jsonEncode({
          'version': 1,
          'connections': {
            'echo': {
              'fingerprint': echo.fingerprint,
              'fetchedAt': '2026-12-01T00:00:00.000Z',
              'checkedAt': '2026-12-01T00:00:00.000Z',
              'status': 'ok',
              'models': [
                {'id': 'acme/echo', 'name': 'Echo for $key'},
              ],
              'others': [
                {'id': 'acme/notools-$key', 'hidden': 'tools'},
              ],
              'attempts': ['GET /v1/models?key=$key → 200'],
            },
            'other': other,
          },
          'verified': {
            'echo': {
              'fingerprint': echo.checkFingerprint,
              'models': {'acme/echo': '2026-12-01T00:00:00.000Z'},
            },
          },
        }),
      );
      // The first read is offline: nothing is fetched.
      final catalog = Catalog(
        s,
        get: (_, _) async => throw const SocketException('down'),
      );
      final text = file.readAsStringSync();
      expect(text, isNot(contains(key)));
      final saved = jsonDecode(text);
      expect(saved['connections']['other'], other);
      expect(saved['connections']['echo']['models'].single, {
        'id': 'acme/echo',
        'name': 'Echo for [redacted]',
      });
      expect(
        saved['connections']['echo']['others'].single['id'],
        'acme/notools-[redacted]',
      );
      expect(catalog.verified(echo, 'acme/echo'), isTrue);
      expect(catalog.models(echo, all: true).map((m) => m.info.id), [
        'acme/echo',
        'acme/notools-[redacted]',
      ]);
      expect(fx.requests, hasLength(0));
      // A clean cache is not rewritten.
      final pretty = const JsonEncoder.withIndent('  ').convert(saved);
      file.writeAsStringSync(pretty);
      Catalog(s);
      expect(file.readAsStringSync(), pretty);
      expect(
        Directory('${root.path}/store').listSync().map((e) => e.path),
        everyElement(isNot(endsWith('.tmp'))),
      );
    },
  );

  openaiTest(
    'the full upstream list is cached; filtered models come only when asked',
    () async {
      config.writeAsStringSync(
        jsonEncode({
          'schemaVersion': 2,
          'connections': {
            'gw': {
              'protocol': 'openai',
              'baseUrl': fx.url('/gw/v1'),
              'apiKeyEnv': 'GW_TOKEN',
            },
          },
        }),
      );
      final s = settings({'GW_TOKEN': 'gw-key'});
      await Catalog(s).refresh(Catalog(s).connection('gw')!);
      // A new catalog reads the cache only.
      final catalog = Catalog(s);
      final gw = catalog.connection('gw')!;
      expect(catalog.models(gw).map((m) => m.info.id), [
        'acme/coder-large',
        'acme/coder-small',
      ]);
      expect(catalog.models(gw, all: true).map((m) => m.info.id), [
        'acme/coder-large',
        'acme/coder-small',
        'acme/chat-notools',
        'text-embedding-3-small',
      ]);
      expect(catalog.hiddenCount(gw), 2);
      expect(catalog.info(gw, 'acme/chat-notools')?.hidden, 'tools');
      expect(catalog.known(), isNot(contains('gw/text-embedding-3-small')));
    },
  );

  openaiTest(
    'a successful check is kept per connection and model until the connection changes',
    () async {
      config.writeAsStringSync(
        jsonEncode({
          'schemaVersion': 2,
          'connections': {
            'gw': {
              'protocol': 'openai',
              'baseUrl': fx.url('/gw/v1'),
              'apiKeyEnv': 'GW_TOKEN',
            },
          },
        }),
      );
      final s = settings({'GW_TOKEN': 'gw-key'});
      var catalog = Catalog(s);
      var gw = catalog.connection('gw')!;
      expect(catalog.verified(gw, 'acme/coder-large'), isFalse);
      catalog.cache.check(gw, 'acme/coder-large', ok: true);
      catalog.cache.check(gw, 'acme/coder-small', ok: false);
      // Read back from disk.
      catalog = Catalog(s);
      gw = catalog.connection('gw')!;
      expect(catalog.verified(gw, 'acme/coder-large'), isTrue);
      expect(catalog.verified(gw, 'acme/coder-small'), isFalse);
      final cache = File('${root.path}/store/models-cache.json');
      expect(cache.readAsStringSync(), isNot(contains('gw-key')));
      // A failed check clears an earlier success.
      catalog.cache.check(gw, 'acme/coder-large', ok: false);
      expect(catalog.verified(gw, 'acme/coder-large'), isFalse);
      catalog.cache.check(gw, 'acme/coder-large', ok: true);
      for (final (field, value) in [
        ('apiKeyEnv', 'OTHER_TOKEN'),
        ('baseUrl', fx.url('/plain/v1')),
        ('protocol', 'anthropic'),
        ('stream', true),
      ]) {
        final before = Map.of(s.connections['gw'] as Map);
        s.connections['gw'][field] = value;
        expect(
          Catalog(s).verified(Catalog(s).connection('gw')!, 'acme/coder-large'),
          isFalse,
          reason: field,
        );
        s.connections['gw'] = before;
        expect(
          Catalog(s).verified(Catalog(s).connection('gw')!, 'acme/coder-large'),
          isTrue,
          reason: 'back to the checked $field',
        );
      }
    },
  );

  openaiTest(
    'first setup: custom gateway, discovered list, chat uses that model and key',
    () async {
      final t = await drive(
        ['init'],
        [
          ('Choose [', ':custom'),
          ('Base URL', fx.url('/gw/v1')),
          ('Choose [1]', ''),
          ('Connection name [local]', 'gw'),
          ('API key for', 'gw-key'),
          ('Number, search or model ID [1]', 'small'),
        ],
        env: {'GW_TOKEN': 'gw-key'},
      );
      final output = t.writes.join();
      expect(
        output,
        contains('✓ gw: 2 models (2 without chat or tool support hidden)'),
      );
      expect(output, contains('Default model: gw/acme/coder-small'));
      final saved = jsonDecode(config.readAsStringSync());
      expect(saved['schemaVersion'], 2);
      final gw = saved['connections']['gw'];
      expect(gw['protocol'], 'openai');
      expect(gw['baseUrl'], fx.url('/gw/v1'));
      expect(gw['credential']['key'], 'gw-key');
      expect(gw['apiKeyEnv'], isNull);
      expect(saved['defaultModel'], 'gw/acme/coder-small');
      expect(output, isNot(contains('gw-key')));
      if (!Platform.isWindows) expect(config.statSync().mode & 0x1ff, 0x180);

      final chat = await drive(
        [],
        [('you> ', 'hello'), ('you> ', '/exit')],
        env: {'GW_TOKEN': 'wrong-value'},
      );
      expect(
        chat.writes.join(),
        contains('Hello from acme/coder-small via gw'),
      );
      final posted = fx.requests.where((r) => r['method'] == 'POST').single;
      expect(posted['authorization'], 'Bearer gw-key');
      expect(
        fx.requests.map((r) => r['authorization']),
        isNot(contains(contains('official-openai-key'))),
      );
    },
  );

  openaiTest(
    'no model list: IDs are typed, checked only when asked, and used',
    () async {
      final t = await drive(
        ['init'],
        [
          ('Choose [', ':custom'),
          ('Base URL', fx.url('/nolist/v1')),
          ('Choose [1]', ''),
          ('Connection name [local]', 'corp'),
          ('API key for', 'corp-key'),
          ('Model IDs', 'corp-a, corp-typo'),
          ('Choose [1]', '2'),
          // corp-typo failed: edit it, still wrong, then remove it.
          ('Choose [1]', '1'),
          ('Model ID [corp-typo]', 'corp-typo2'),
          ('Choose [1]', '2'),
        ],
        env: {'CORP_TOKEN': 'corp-key'},
      );
      final output = t.writes.join();
      expect(output, contains('corp does not offer a model list'));
      expect(output, contains('/nolist/v1/models → 404'));
      expect(output, contains('✓ corp-a'));
      expect(output, contains('✗ corp-typo  notFound (HTTP 404)'));
      // The fixture answers every model; the checks really were sent.
      final checks = fx.requests.where((r) => r['method'] == 'POST').toList();
      expect(checks.map((r) => (r['body'] as Map)['model']), [
        'corp-a',
        'corp-typo',
        'corp-typo2',
      ]);
      expect(
        checks.map((r) => r['authorization']),
        everyElement('Bearer corp-key'),
      );
      final saved = jsonDecode(config.readAsStringSync());
      expect(saved['connections']['corp']['discovery'], 'off');
      expect(saved['connections']['corp']['models'], ['corp-a']);
      expect(saved['defaultModel'], 'corp/corp-a');

      fx.requests.clear();
      final chat = await drive(
        [],
        [('you> ', 'hello'), ('you> ', '/exit')],
        env: {'CORP_TOKEN': 'corp-key'},
      );
      expect(chat.writes.join(), contains('Hello from corp-a via nolist'));
      // Discovery is off now, so nothing asks for a list again.
      expect(fx.requests.where((r) => r['method'] == 'GET'), isEmpty);
    },
  );

  openaiTest('the check reports a model that refuses tool calls', () async {
    final t = await drive(
      ['init'],
      [
        ('Choose [', ':custom'),
        ('Base URL', fx.url('/nolist/v1')),
        ('Choose [1]', ''),
        ('Connection name [local]', 'corp'),
        ('API key for', 'corp-key'),
        ('Model IDs', 'corp-notools'),
        ('Choose [1]', '2'),
        ('Choose [1]', '3'),
      ],
      env: {'CORP_TOKEN': 'corp-key'},
    );
    final output = t.writes.join();
    expect(
      output,
      contains('corp-notools  answers, but refused the tool definition'),
    );
    final checks = fx.requests.where((r) => r['method'] == 'POST').toList();
    expect(checks, hasLength(2));
    expect((checks.first['body'] as Map)['tools'], isNotNull);
    expect((checks.last['body'] as Map)['tools'] ?? [], hasLength(0));
    // Kept as asked, marked by the user's choice rather than the check.
    final saved = jsonDecode(config.readAsStringSync());
    expect(saved['connections']['corp']['models'], ['corp-notools']);
    final catalog = Catalog(settings({'CORP_TOKEN': 'corp-key'}));
    expect(
      catalog.verified(catalog.connection('corp')!, 'corp-notools'),
      isFalse,
    );
  });

  openaiTest(
    'a model that answers the check is recorded as verified',
    () async {
      await drive(
        ['init'],
        [
          ('Choose [', ':custom'),
          ('Base URL', fx.url('/nolist/v1')),
          ('Choose [1]', ''),
          ('Connection name [local]', 'corp'),
          ('API key for', 'corp-key'),
          ('Model IDs', 'corp-a corp-typo'),
          ('Choose [1]', '2'),
          ('Choose [1]', '3'),
        ],
        env: {'CORP_TOKEN': 'corp-key'},
      );
      final catalog = Catalog(settings({'CORP_TOKEN': 'corp-key'}));
      final corp = catalog.connection('corp')!;
      expect(catalog.verified(corp, 'corp-a'), isTrue);
      expect(catalog.verified(corp, 'corp-typo'), isFalse);
    },
  );

  openaiTest('typed IDs are not checked unless the user chooses to', () async {
    await drive(
      ['init'],
      [
        ('Choose [', ':custom'),
        ('Base URL', fx.url('/nolist/v1')),
        ('Choose [1]', ''),
        ('Connection name [local]', 'corp'),
        ('API key for', 'corp-key'),
        ('Model IDs', 'corp-a'),
        ('Choose [1]', ''),
      ],
      env: {'CORP_TOKEN': 'corp-key'},
    );
    expect(fx.requests.where((r) => r['method'] == 'POST'), isEmpty);
  });

  openaiTest(
    'a 401 accepts a replacement key without exposing either key',
    () async {
      final t = await drive(
        ['init'],
        [
          ('Choose [', ':custom'),
          ('Base URL', fx.url('/gw/v1')),
          ('Choose [1]', ''),
          ('Connection name [local]', 'gw'),
          ('API key for', 'expired-key-ending-9f2a'),
          ('Choose [1]', '1'),
          ('API key for', 'gw-key'),
          ('Number, search or model ID [1]', ''),
        ],
        env: {'STALE_TOKEN': 'expired-key-ending-9f2a', 'GW_TOKEN': 'gw-key'},
      );
      final output = t.writes.join();
      expect(output, contains('gw rejected authentication (HTTP 401)'));
      expect(output, isNot(contains('9f2a')));
      expect(output, isNot(contains('expired-key')));
      final saved = jsonDecode(config.readAsStringSync());
      expect(saved['connections']['gw']['credential']['key'], 'gw-key');
      expect(saved['defaultModel'], 'gw/acme/coder-large');
    },
  );

  openaiTest('a connection whose key is rejected is not saved', () async {
    final t = await drive(
      ['init'],
      [
        ('Choose [', ':custom'),
        ('Base URL', fx.url('/gw/v1')),
        ('Choose [1]', ''),
        ('Connection name [local]', 'gw'),
        ('API key for', 'expired-key-ending-9f2a'),
        // Back to the form: the address and protocol are offered again.
        ('Choose [1]', '2'),
        ('${fx.url('/gw/v1')}]', ''),
        ('Choose [1]', ''),
        ('API key for', 'wrong-replacement'),
        ('Choose [1]', '<EOF>'),
      ],
      env: {'STALE_TOKEN': 'expired'},
      code: 1,
    );
    expect(t.writes.join(), contains('gw rejected authentication'));
    // Input ended at the second rejection: nothing was written.
    expect(config.existsSync(), isFalse);
  });

  openaiTest(
    'a local server found on the first screen is offered, with Ollama context lengths',
    () async {
      final terminal = TestTerminal([
        ('Choose [', ':local'),
        ('Number, search or model ID [1]', ''),
      ]);
      final host = HarnessHost(
        terminal,
        Platform.operatingSystem,
        envWith({}),
        work,
      );
      final s = Settings(host, {});
      final catalog = Catalog(s);
      final spec = await Setup(
        s,
        catalog,
        LineSetupUi(s, Input(terminal.lines)),
        localProbe: () async => ('Ollama', fx.url('/local/v1')),
      ).run(firstRun: true);
      final output = terminal.writes.join();
      expect(output, contains('Ollama found at ${fx.url('/local/v1')}'));
      expect(spec, 'local/qwen3:14b');
      expect(output, contains('41k'));
      expect(
        catalog.info(catalog.connection('local')!, 'qwen3:14b')!.contextWindow,
        40960,
      );
      final saved = jsonDecode(config.readAsStringSync());
      expect(saved['connections']['local'], {
        'protocol': 'openai',
        'baseUrl': fx.url('/local/v1'),
        'noAuth': true,
      });
      expect(saved['defaultModel'], 'local/qwen3:14b');
    },
  );

  openaiTest(
    'without a model list, Ctrl+T (or :protocol) tries another protocol',
    () async {
      final t = await drive(
        ['init'],
        [
          ('Choose [', ':custom'),
          ('Base URL', fx.url('/nolist/v1')),
          ('Choose [1]', ''),
          ('Connection name [local]', 'corp'),
          ('API key for', 'corp-key'),
          ('Model IDs', ':protocol'),
          ('Choose [1]', 'anthropic'),
          ('API key for', 'corp-key'),
          ('Model IDs', 'corp-a'),
          ('Choose [1]', ''),
        ],
        env: {'CORP_TOKEN': 'corp-key'},
      );
      final output = t.writes.join();
      expect(output, contains('/nolist/v1/models → 404'));
      expect(output, contains('/nolist/v1/v1/models → 404'));
      final lists = fx.requests.where((r) => r['method'] == 'GET').toList();
      // The second try spoke Anthropic: its key header, not a bearer token.
      expect(lists.last['x-api-key'], 'corp-key');
      expect(lists.last['authorization'], isNull);
      final saved = jsonDecode(config.readAsStringSync());
      expect(saved['connections']['corp']['protocol'], 'anthropic');
      expect(saved['connections']['corp']['models'], ['corp-a']);
    },
    skip: providers.containsKey('anthropic') ? false : 'needs Anthropic',
  );

  test(
    'Azure OpenAI is not probed; deployments are typed',
    () async {
      final t = await drive(
        [
          'connect',
          'add',
          'az',
          '--base-url',
          'https://example-team.openai.azure.com/openai',
          '--protocol',
          'openai-chat',
          '--key-env',
          'AZ_KEY',
          '--models',
          'gpt-dep',
        ],
        [],
        env: {'AZ_KEY': 'az-secret'},
      );
      expect(t.writes.join(), contains('Azure OpenAI lists no deployments'));
      final saved = jsonDecode(config.readAsStringSync());
      expect(saved['connections']['az'], {
        'protocol': 'openai',
        'baseUrl': 'https://example-team.openai.azure.com/openai',
        'apiKeyEnv': 'AZ_KEY',
        'discovery': 'off',
        'models': ['gpt-dep'],
      });
    },
    skip: providers.containsKey('openai') ? false : 'needs the OpenAI adapter',
  );

  openaiTest(
    'keys stay with their own connection for listing and chat',
    () async {
      config.writeAsStringSync(
        jsonEncode({
          'schemaVersion': 2,
          'defaultModel': 'corp/corp-a',
          'connections': {
            'gw': {
              'protocol': 'openai',
              'baseUrl': fx.url('/gw/v1'),
              'apiKeyEnv': 'GW_TOKEN',
            },
            'corp': {
              'protocol': 'openai',
              'baseUrl': fx.url('/nolist/v1'),
              'apiKeyEnv': 'CORP_TOKEN',
              'discovery': 'off',
              'models': ['corp-a'],
            },
          },
        }),
      );
      final keys = {'GW_TOKEN': 'gw-key', 'CORP_TOKEN': 'corp-key'};
      final t = await drive([], [
        ('you> ', '/model'),
        ('you> ', 'hello'),
        ('you> ', '/model gw/acme/coder-large'),
        ('you> ', 'again'),
        ('you> ', '/exit'),
      ], env: keys);
      final output = t.writes.join();
      expect(output, contains('gw/acme/coder-large  262k  \$0.22 / \$0.95'));
      expect(output, contains('Hello from corp-a via nolist'));
      expect(output, contains('Hello from acme/coder-large via gw'));
      for (final r in fx.requests) {
        final path = r['path'] as String;
        expect(
          r['authorization'],
          path.startsWith('/gw') ? 'Bearer gw-key' : 'Bearer corp-key',
          reason: path,
        );
      }
    },
  );

  openaiTest(
    '/model matches words, reports ambiguity and accepts custom IDs',
    () async {
      config.writeAsStringSync(
        jsonEncode({
          'schemaVersion': 2,
          'defaultModel': 'gw/acme/coder-large',
          'connections': {
            'gw': {
              'protocol': 'openai',
              'baseUrl': fx.url('/gw/v1'),
              'apiKeyEnv': 'GW_TOKEN',
            },
            'local': {'protocol': 'openai', 'baseUrl': fx.url('/local/v1')},
          },
        }),
      );
      final t = await drive(
        [],
        [
          ('you> ', '/model small'),
          ('you> ', '/model acme'),
          ('you> ', '/model gw/acme/brand-new'),
          ('you> ', '/model nosuch/thing'),
          ('you> ', '/model local/llama-own'),
          ('you> ', '/model small'),
          ('you> ', '/model llama-own'),
          ('you> ', '/exit'),
        ],
        env: {'GW_TOKEN': 'gw-key'},
      );
      final output = t.writes.join();
      // As designed, a single match switches from any connection, and the
      // line names it; an unknown ID stays on the current connection.
      expect(output, contains('Active model: local/llama-own'));
      expect(
        'Active model: gw/acme/coder-small'.allMatches(output),
        hasLength(2),
      );
      expect(output, contains('Active model: gw/llama-own'));
      expect(output, contains('Active model: gw/acme/coder-small'));
      expect(output, contains('Several models match acme'));
      expect(output, contains('Active model: gw/acme/brand-new'));
      expect(output, contains('Unknown connection nosuch'));
    },
  );

  openaiTest(
    'replacing an explicit env reference persists after restart',
    () async {
      final legacy = {
        'schemaVersion': 2,
        'defaultModel': 'squirrel/acme/coder-large',
        'connections': {
          'squirrel': {
            'protocol': 'openai',
            'baseUrl': fx.url('/gw/v1'),
            'apiKeyEnv': 'OLD_SQUIRREL_KEY',
          },
        },
      };
      config.writeAsStringSync(jsonEncode(legacy));
      final t = await drive(
        [],
        [
          ('you> ', 'first attempt'),
          ('you> ', '/connect squirrel'),
          ('API key for squirrel', 'gw-key'),
          ('you> ', 'second attempt'),
          ('you> ', '/exit'),
        ],
        env: {'OLD_SQUIRREL_KEY': 'expired-gateway-credential'},
      );
      expect(t.writes.join(), contains('then send your message again'));
      expect(t.writes.join(), contains('Hello from acme/coder-large via gw'));
      expect(config.readAsStringSync(), isNot(contains('OLD_SQUIRREL_KEY')));
      expect(
        config.readAsStringSync(),
        isNot(contains('expired-gateway-credential')),
      );
      await drive([], [('you> ', 'after restart'), ('you> ', '/exit')]);
      expect(fx.requests.map((r) => r['authorization']), [
        'Bearer expired-gateway-credential',
        'Bearer gw-key',
        'Bearer gw-key',
        'Bearer gw-key',
      ]);

      // Editing a key's endpoint outside the CLI cannot send it to that route.
      final changed = jsonDecode(config.readAsStringSync());
      changed['connections']['squirrel']['baseUrl'] = fx.url('/nolist/v1');
      config.writeAsStringSync(jsonEncode(changed));
      fx.requests.clear();
      final blocked = await drive([], [
        ('you> ', 'keep private'),
        ('you> ', '/exit'),
      ]);
      expect(blocked.writes.join(), contains('API key required for squirrel'));
      expect(fx.requests, isEmpty);
    },
  );

  openaiTest('a key cannot be saved in a Git checkout', () async {
    Directory('${work.path}/.git').createSync();
    final path = '${work.path}/config.json';
    final t = await drive(
      ['init', '--config', path],
      [
        ('Choose [', ':custom'),
        ('Base URL', fx.url('/gw/v1')),
        ('Choose [1]', ''),
        ('Connection name', 'gw'),
        ('API key for', 'gw-key'),
      ],
      code: 1,
    );
    expect(t.errors.join(), contains('outside the Git checkout'));
    expect(File(path).existsSync(), isFalse);
    expect(fx.requests, isEmpty);
  });

  test(
    'a stale config writer cannot overwrite a key saved by another process',
    () {
      final first = settings(), second = settings();
      first.connections['fixture'] = <String, dynamic>{
        'protocol': providers.keys.first,
        'baseUrl': fx.url('/gw/v1'),
      };
      first.setKey(first.connections['fixture'], 'initial-key');
      first.save();
      expect(() => second.save(), throwsFormatException);
      expect(
        settings().connections['fixture']['credential']['key'],
        'initial-key',
      );
    },
  );

  openaiTest(
    'schema 1 profiles keep working and are upgraded with a backup on the first change',
    () async {
      final original = const JsonEncoder.withIndent('  ').convert({
        'schemaVersion': 1,
        'defaultProfile': 'work',
        'profiles': {
          'work': {
            'provider': 'openai',
            'model': 'corp-a',
            'apiKeyEnv': 'CORP_TOKEN',
            'baseUrl': fx.url('/nolist/v1'),
            'tier': 'semi_auto',
          },
          'cheap': {
            'provider': 'openai',
            'model': 'corp-b',
            'apiKeyEnv': 'CORP_TOKEN',
            'baseUrl': fx.url('/nolist/v1'),
          },
          'official': {'provider': 'openai', 'model': 'gpt-4.1'},
        },
      });
      config.writeAsStringSync(original);
      final s = settings();
      // Profiles disagree on the tier, so each alias keeps its own.
      expect(s.aliases['work'], {'model': 'local/corp-a', 'tier': 'semi_auto'});
      expect(s.defaultTier, 'safe');
      expect(s.aliases['cheap'], {'model': 'local/corp-b'});
      expect(s.aliases['official'], {'model': 'openai/gpt-4.1'});
      expect(s.connections.keys, ['local', 'openai']);
      expect(Catalog(s).connection('openai')!.key(s.host.environment), isNull);
      expect(s.defaultModel, 'work');
      final chat = await drive(
        ['--profile', 'cheap'],
        [('you> ', 'hello'), ('you> ', '/exit')],
        env: {'CORP_TOKEN': 'corp-key'},
      );
      expect(chat.writes.join(), contains('Hello from corp-b via nolist'));
      // The first start upgrades the file and keeps the original.
      expect(chat.errors.join(), contains('config.v1.json'));
      expect(File('${root.path}/config.v1.json').readAsStringSync(), original);
      var upgraded = jsonDecode(config.readAsStringSync());
      expect(upgraded['schemaVersion'], 2);
      expect(upgraded['defaultModel'], 'work');
      expect(upgraded['aliases']['cheap'], {'model': 'local/corp-b'});
      expect(upgraded.containsKey('profiles'), isFalse);

      await drive(['config', 'set', 'default', 'cheap'], []);
      upgraded = jsonDecode(config.readAsStringSync());
      expect(upgraded['defaultModel'], 'cheap');
      // --profile keeps working after the upgrade.
      final again = await drive(
        ['--profile', 'work'],
        [('you> ', 'hello'), ('you> ', '/exit')],
        env: {'CORP_TOKEN': 'corp-key'},
      );
      expect(again.writes.join(), contains('Hello from corp-a via nolist'));
      expect(File('${root.path}/config.v1.json').readAsStringSync(), original);
    },
  );

  openaiTest(
    'a tier shared by every profile becomes policy.defaultTier',
    () async {
      config.writeAsStringSync(
        jsonEncode({
          'schemaVersion': 1,
          'defaultProfile': 'pl',
          'profiles': {
            'pl': {
              'provider': 'openai',
              'model': 'acme/coder-small',
              'apiKeyEnv': 'GW_TOKEN',
              'baseUrl': fx.url('/plain'),
              'tier': 'semi_auto',
            },
          },
        }),
      );
      final s = settings();
      expect(s.aliases['pl'], {'model': 'local/acme/coder-small'});
      expect(s.defaultTier, 'semi_auto');
      expect(s.data['policy'], {'defaultTier': 'semi_auto'});
      // Listing models reads the list under /v1 without a session start.
      final t = await drive(['models'], [], env: {'GW_TOKEN': 'gw-key'});
      expect(t.writes.join(), contains('acme/coder-large'));
    },
  );

  openaiTest(
    'connect, models and config set default work without a terminal',
    () async {
      final keys = {'GW_TOKEN': 'gw-key', 'CORP_TOKEN': 'corp-key'};
      var t = await drive(
        [
          'connect',
          'add',
          'gw',
          '--base-url',
          fx.url('/gw/v1'),
          '--key-env',
          'GW_TOKEN',
        ],
        [],
        env: keys,
      );
      expect(t.writes.join(), contains('Models: ok (2 models, 2 hidden)'));
      t = await drive(
        [
          'connect',
          'add',
          'corp',
          '--base-url',
          fx.url('/nolist/v1'),
          '--key-env',
          'CORP_TOKEN',
          '--models',
          'corp-a',
        ],
        [],
        env: keys,
      );
      expect(t.writes.join(), contains('Models: unsupported'));
      t = await drive(['models', '--json'], [], env: keys);
      final rows = t.writes
          .join()
          .trim()
          .split('\n')
          .map((l) => jsonDecode(l))
          .toList();
      expect(rows.map((r) => r['spec']), [
        'gw/acme/coder-large',
        'gw/acme/coder-small',
        'corp/corp-a',
      ]);
      expect(rows.first['contextWindow'], 262144);
      expect(rows.last['source'], 'manual');
      t = await drive(['models', 'gw', 'small'], [], env: keys);
      expect(t.writes.join().trim(), startsWith('gw/acme/coder-small'));
      t = await drive(['connect', 'list'], [], env: keys);
      expect(t.writes.join(), contains('added by hand'));
      expect(t.writes.join(), isNot(contains('gw-key')));
      await drive(
        ['config', 'set', 'default', 'gw/acme/coder-small'],
        [],
        env: keys,
      );
      await drive(
        ['config', 'set', 'default', 'nosuch/x'],
        [],
        env: keys,
        code: 1,
      );
      var saved = jsonDecode(config.readAsStringSync());
      saved['aliases'] = {
        'work': {'model': 'corp/corp-a'},
      };
      saved['favorites'] = ['work', 'gw/acme/coder-small'];
      saved['defaultModel'] = 'work';
      config.writeAsStringSync(jsonEncode(saved));
      await drive(['connect', 'remove', 'corp'], [], env: keys);
      saved = jsonDecode(config.readAsStringSync());
      expect(saved['connections'].keys, ['gw']);
      // An alias on the removed connection goes with it, everywhere.
      expect(saved['aliases'], isEmpty);
      expect(saved['favorites'], ['gw/acme/coder-small']);
      expect(saved.containsKey('defaultModel'), isFalse);
      await drive(
        [
          'connect',
          'add',
          'leak',
          '--base-url',
          'http://example.com/v1',
          '--key-env',
          'GW_TOKEN',
        ],
        [],
        env: keys,
        code: 1,
      );
    },
  );

  test(
    'a key pasted as a variable name is refused without echoing it',
    () async {
      final t = await drive(
        [
          'connect',
          'add',
          'gw',
          '--base-url',
          fx.url('/gw/v1'),
          '--key-env',
          'sk-live-abcdef123456',
        ],
        [],
        code: 1,
      );
      expect(
        [...t.writes, ...t.errors].join(),
        isNot(contains('sk-live-abcdef123456')),
      );
      expect(config.existsSync(), isFalse);
    },
  );
}
