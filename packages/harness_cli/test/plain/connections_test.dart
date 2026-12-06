import 'dart:convert';
import 'dart:io';
import 'package:harness_cli/harness_cli.dart';
import 'package:harness_cli/src/app/catalog.dart';
import 'package:harness_cli/src/app/config.dart';
import 'package:harness_cli/src/app/providers.dart';
import 'package:test/test.dart';
import '../../tool/model_fixture.dart';
import '../support/cli_terminal.dart';

/// Most flows here talk to the fixture's OpenAI-style endpoints; a build
/// without that adapter skips them.
final skipOpenAi = providers.containsKey('openai')
    ? false
    : 'needs the OpenAI adapter';
void openaiTest(String name, dynamic Function() body) =>
    test(name, body, skip: skipOpenAi);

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
    'first setup: custom gateway, discovered list, chat uses that model and key',
    () async {
      final t = await drive(
        ['init'],
        [
          ('Choose [', ':custom'),
          ('Base URL', fx.url('/gw/v1')),
          ('Choose [1]', ''),
          ('Connection name [local]', 'gw'),
          ('API key variable (empty for none)', 'GW_TOKEN'),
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
      expect(saved['connections']['gw'], {
        'protocol': 'openai',
        'baseUrl': fx.url('/gw/v1'),
        'apiKeyEnv': 'GW_TOKEN',
      });
      expect(saved['defaultModel'], 'gw/acme/coder-small');
      expect(config.readAsStringSync(), isNot(contains('gw-key')));

      final chat = await drive(
        [],
        [('you> ', 'hello'), ('you> ', '/exit')],
        env: {'GW_TOKEN': 'gw-key'},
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
          ('API key variable', 'CORP_TOKEN'),
          ('Model IDs', 'corp-a, corp-typo'),
          ('Choose [1]', '2'),
          ('Choose [1]', ''),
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

  openaiTest('typed IDs are not checked unless the user chooses to', () async {
    await drive(
      ['init'],
      [
        ('Choose [', ':custom'),
        ('Base URL', fx.url('/nolist/v1')),
        ('Choose [1]', ''),
        ('Connection name [local]', 'corp'),
        ('API key variable', 'CORP_TOKEN'),
        ('Model IDs', 'corp-a'),
        ('Choose [1]', ''),
      ],
      env: {'CORP_TOKEN': 'corp-key'},
    );
    expect(fx.requests.where((r) => r['method'] == 'POST'), isEmpty);
  });

  openaiTest(
    'a rejected key names the variable and accepts another one',
    () async {
      final t = await drive(
        ['init'],
        [
          ('Choose [', ':custom'),
          ('Base URL', fx.url('/gw/v1')),
          ('Choose [1]', ''),
          ('Connection name [local]', 'gw'),
          ('API key variable', 'STALE_TOKEN'),
          ('API key environment variable [STALE_TOKEN]', 'GW_TOKEN'),
          ('Number, search or model ID [1]', ''),
        ],
        env: {'STALE_TOKEN': 'expired', 'GW_TOKEN': 'gw-key'},
      );
      final output = t.writes.join();
      expect(output, contains('gw rejected the key in STALE_TOKEN (401)'));
      expect(output, isNot(contains('expired')));
      final saved = jsonDecode(config.readAsStringSync());
      expect(saved['connections']['gw']['apiKeyEnv'], 'GW_TOKEN');
      expect(saved['defaultModel'], 'gw/acme/coder-large');
    },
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
      // From another connection a partial name does not silently switch
      // endpoints; an unknown ID stays on the current one.
      expect(output, contains('small only matches gw/acme/coder-small'));
      expect(output, contains('Active model: local/llama-own'));
      expect(output, isNot(contains('Active model: gw/acme/llama-own')));
      expect(output, contains('Active model: gw/acme/coder-small'));
      expect(output, contains('Several models match acme'));
      expect(output, contains('Active model: gw/acme/brand-new'));
      expect(output, contains('Unknown connection nosuch'));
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
      expect(s.aliases['work'], {'model': 'local/corp-a', 'tier': 'semi_auto'});
      expect(s.aliases['cheap'], {'model': 'local/corp-b'});
      expect(s.aliases['official'], {'model': 'openai/gpt-4.1'});
      expect(s.connections.keys, ['local']);
      expect(s.defaultModel, 'work');
      final chat = await drive(
        ['--profile', 'cheap'],
        [('you> ', 'hello'), ('you> ', '/exit')],
        env: {'CORP_TOKEN': 'corp-key'},
      );
      expect(chat.writes.join(), contains('Hello from corp-b via nolist'));
      expect(config.readAsStringSync(), original);
      expect(File('${root.path}/config.v1.json').existsSync(), isFalse);

      final t = await drive(['config', 'set', 'default', 'cheap'], []);
      expect(t.errors.join(), contains('config.v1.json'));
      expect(File('${root.path}/config.v1.json').readAsStringSync(), original);
      final upgraded = jsonDecode(config.readAsStringSync());
      expect(upgraded['schemaVersion'], 2);
      expect(upgraded['defaultModel'], 'cheap');
      expect(upgraded.containsKey('profiles'), isFalse);
    },
  );

  openaiTest('listing models never rewrites a schema 1 file', () async {
    final original = jsonEncode({
      'schemaVersion': 1,
      'defaultProfile': 'pl',
      'profiles': {
        'pl': {
          'provider': 'openai',
          'model': 'acme/coder-small',
          'apiKeyEnv': 'GW_TOKEN',
          'baseUrl': fx.url('/plain'),
        },
      },
    });
    config.writeAsStringSync(original);
    final t = await drive(['models'], [], env: {'GW_TOKEN': 'gw-key'});
    // Found under /v1, but the file stays as the user wrote it.
    expect(t.writes.join(), contains('acme/coder-large'));
    expect(config.readAsStringSync(), original);
    expect(File('${root.path}/config.v1.json').existsSync(), isFalse);
  });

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
