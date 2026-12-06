import 'dart:convert';
import 'dart:io';
import 'package:harness_cli/src/app/config.dart';
import 'package:harness_cli/src/app/controller.dart';
import 'package:harness_cli/src/app/conversation.dart';
import 'package:harness_cli/src/app/host.dart';
import 'package:harness_cli/src/app/providers.dart';
import 'package:harness_cli/src/tui/app.dart';
import 'package:nocterm/nocterm.dart' show Size;
import 'package:nocterm/nocterm_test.dart';
import 'package:test/test.dart';
import '../../tool/model_fixture.dart';
import '../support/cli_terminal.dart';

void main() {
  final skip = providers.containsKey('openai')
      ? false
      : 'needs the OpenAI adapter';
  late ModelFixture fx;
  late Directory root, project;
  late File config;
  late AgentController agent;
  late ConversationScreen screen;
  setUp(() async {
    fx = await ModelFixture.start();
    root = Directory.systemTemp.createTempSync();
    project = Directory('${root.path}/project')..createSync();
    config = File('${root.path}/config.json')
      ..writeAsStringSync(
        jsonEncode({
          'schemaVersion': 2,
          'defaultModel': 'corp/corp-a',
          'ui': {'language': 'en'},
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
    final host = HarnessHost(TestTerminal([]), Platform.operatingSystem, {
      'GW_TOKEN': 'gw-key',
      'CORP_TOKEN': 'corp-key',
    }, project);
    agent = AgentController(
      Settings(host, {
        '--store': '${root.path}/store',
        '--config': config.path,
      }),
      project,
    );
    screen = ConversationScreen(agent);
    agent.view = screen;
    agent.initialize(banner: false);
    screen.replay();
  });
  tearDown(() async {
    await fx.close();
    root.deleteSync(recursive: true);
  });
  Future<void> waitFor(NoctermTester t, bool Function() ready) async {
    final watch = Stopwatch()..start();
    while (!ready() && watch.elapsed < const Duration(seconds: 15)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await t.pump();
    }
    await t.pump();
    expect(ready(), isTrue, reason: t.terminalState.getText());
  }

  Future<void> ctrl(NoctermTester t, LogicalKey key) => t.sendKeyEvent(
    KeyboardEvent(logicalKey: key, modifiers: const ModifierKeys(ctrl: true)),
  );
  Map<String, dynamic> saved() => jsonDecode(config.readAsStringSync());

  test(
    '/model lists every connection, searches, switches, and chat follows',
    () => testNocterm('model picker', (t) async {
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      expect(agent.modelName, 'corp/corp-a');
      await t.enterText('/model');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title == 'Switch model');
      final shown = t.terminalState.getText();
      expect(shown, contains('gw · OpenAI Chat · 2'));
      expect(shown, contains('gw/acme/coder-large'));
      expect(shown, contains('262k'));
      expect(shown, contains(r'$0.22 / $0.95'));
      expect(shown, contains('corp · OpenAI Chat · added by hand · 1'));
      await t.enterText('small');
      await t.sendEnter();
      await waitFor(t, () => screen.picker == null);
      expect(agent.modelName, 'gw/acme/coder-small');
      await t.enterText('hello');
      await t.sendEnter();
      await waitFor(t, () => agent.active == null);
      expect(
        t.terminalState,
        containsText('Hello from acme/coder-small via gw'),
      );
      final chat = fx.requests.where((r) => r['method'] == 'POST').single;
      expect(chat['authorization'], 'Bearer gw-key');
    }, size: const Size(110, 40)),
    skip: skip,
  );

  test(
    'Tab sets the default, Ctrl+F favors, custom IDs and Ctrl+P cycle',
    () => testNocterm('favorites', (t) async {
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      Future<void> open() async {
        await t.enterText('/model');
        await t.sendEnter();
        await waitFor(t, () => screen.picker?.title == 'Switch model');
      }

      await open();
      await t.enterText('small');
      await t.sendKey(LogicalKey.tab);
      await waitFor(t, () => screen.picker == null);
      expect(saved()['defaultModel'], 'gw/acme/coder-small');

      await open();
      await t.enterText('large');
      await ctrl(t, LogicalKey.keyF);
      await waitFor(t, () => saved()['favorites'].length == 2);
      // The list reopens with the same search, so more can be marked.
      expect(screen.picker?.filter, 'large');
      await t.sendEscape();
      await waitFor(t, () => screen.picker == null);

      await open();
      await t.enterText('gw/brand-new');
      expect(t.terminalState, containsText('Use custom ID'));
      await t.sendEnter();
      await waitFor(t, () => screen.picker == null);
      expect(agent.modelName, 'gw/brand-new');
      expect(saved()['favorites'], [
        'gw/acme/coder-small',
        'gw/acme/coder-large',
        'gw/brand-new',
      ]);

      await ctrl(t, LogicalKey.keyP);
      await t.pump();
      expect(agent.modelName, 'gw/acme/coder-small');
      expect(t.terminalState, containsText('★ 1/3'));
      await ctrl(t, LogicalKey.keyP);
      await t.pump();
      expect(agent.modelName, 'gw/acme/coder-large');
    }, size: const Size(110, 40)),
    skip: skip,
  );

  test(
    '→ edits a model override that the next turn uses',
    () => testNocterm('edit', (t) async {
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('/model');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title == 'Switch model');
      await t.enterText('large');
      await t.sendKey(LogicalKey.arrowRight);
      await waitFor(t, () => screen.picker?.title == 'gw/acme/coder-large');
      expect(t.terminalState, containsText('262144 (from the endpoint)'));
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.textInput == true);
      await t.enterText('300000');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title == 'gw/acme/coder-large');
      expect(t.terminalState, containsText('300000 (yours)'));
      await t.sendEscape();
      await waitFor(t, () => screen.picker?.title == 'Switch model');
      await t.sendEnter();
      await waitFor(t, () => screen.picker == null);
      expect(saved()['models']['gw/acme/coder-large'], {
        'contextWindow': 300000,
      });
      expect(agent.profile['contextWindow'], 300000);
    }, size: const Size(110, 40)),
    skip: skip,
  );

  test(
    '/connect adds a local endpoint and switches to its model',
    () => testNocterm('connect', (t) async {
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('/connect');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.textInput == true);
      await t.enterText(fx.url('/local/v1'));
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title == 'Protocol');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title.contains('name') == true);
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title.contains('API key') == true);
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title == 'Choose a model · local');
      await t.sendEnter();
      await waitFor(t, () => screen.picker == null);
      expect(agent.modelName, 'local/qwen3:14b');
      expect(saved()['connections']['local'], {
        'protocol': 'openai',
        'baseUrl': fx.url('/local/v1'),
      });
      await t.enterText('hello');
      await t.sendEnter();
      await waitFor(t, () => agent.active == null);
      expect(t.terminalState, containsText('Hello from qwen3:14b via local'));
    }, size: const Size(110, 40)),
    skip: skip,
  );

  test(
    'Ctrl+R refreshes; an unreachable list keeps the cache and says so',
    () => testNocterm('offline', (t) async {
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('/model');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title == 'Switch model');
      await t.sendEscape();
      await waitFor(t, () => screen.picker == null);
      await fx.close();
      await t.enterText('/model');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title == 'Switch model');
      await ctrl(t, LogicalKey.keyR);
      await waitFor(
        t,
        () => t.terminalState.getText().contains('offline · cached'),
      );
      expect(t.terminalState, containsText('gw/acme/coder-large'));
      await t.sendEscape();
    }, size: const Size(110, 40)),
    skip: skip,
  );
}
