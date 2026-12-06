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

/// The first start inside the full-screen UI, as designed: the welcome
/// card asks for a connection, then a model, over the offline demo.
void main() {
  final skip = providers.containsKey('openai')
      ? false
      : 'needs the OpenAI adapter';
  late ModelFixture fx;
  late Directory root, project;
  late File config;
  setUp(() async {
    fx = await ModelFixture.start();
    root = Directory.systemTemp.createTempSync();
    project = Directory('${root.path}/project')..createSync();
    config = File('${root.path}/config.json');
  });
  tearDown(() async {
    await fx.close();
    root.deleteSync(recursive: true);
  });

  (AgentController, ConversationScreen) start(Map<String, String> env) {
    final host = HarnessHost(
      TestTerminal([]),
      Platform.operatingSystem,
      env,
      project,
    );
    final agent =
        AgentController(
            Settings(host, {
              '--store': '${root.path}/store',
              '--config': config.path,
              '--model': 'scripted',
            }),
            project,
          )
          ..setupPending = true
          ..startupNote = 'No model is configured yet.';
    final screen = ConversationScreen(agent);
    agent.view = screen;
    agent.initialize(banner: false);
    screen.replay();
    return (agent, screen);
  }

  Future<void> waitFor(NoctermTester t, bool Function() ready) async {
    final watch = Stopwatch()..start();
    while (!ready() && watch.elapsed < const Duration(seconds: 15)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await t.pump();
    }
    await t.pump();
    expect(ready(), isTrue, reason: t.terminalState.getText());
  }

  Future<void> highlight(
    NoctermTester t,
    ConversationScreen screen,
    String value,
  ) async {
    for (var i = 0; i < 20; i++) {
      final p = screen.picker!;
      if (p.options[p.selected].value == value) return;
      await t.sendKey(LogicalKey.arrowDown);
    }
    fail('No row $value');
  }

  test(
    'connect a gateway, choose a model, then chat with it',
    () => testNocterm('first run', (t) async {
      final (agent, screen) = start({
        'HARNESS_LANG': 'en',
        'OPENAI_API_KEY': 'misleading-openai-key',
        'OPENAI_BASE_URL': fx.url('/wrong/v1'),
      });
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await waitFor(t, () => screen.picker?.title == 'Choose a connection');
      expect(t.terminalState, containsText('no model configured'));
      expect(t.terminalState, containsText('Esc leaves without saving'));
      await highlight(t, screen, ':custom');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.textInput == true);
      await t.enterText(fx.url('/gw/v1'));
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title == 'Protocol');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title.contains('name') == true);
      await t.enterText('gw');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title.contains('API key') == true);
      expect(screen.picker!.secret, isTrue);
      await t.enterText('gw-key');
      await t.pump();
      expect(t.terminalState, isNot(containsText('gw-key')));
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title == 'Choose a model · gw');
      expect(t.terminalState, containsText('acme/coder-large'));
      await t.enterText('small');
      await t.sendEnter();
      await waitFor(t, () => screen.picker == null);
      expect(agent.setupPending, isFalse);
      expect(agent.modelName, 'gw/acme/coder-small');
      expect(
        t.terminalState,
        containsText('Default model: gw/acme/coder-small'),
      );
      expect(t.terminalState, isNot(containsText('no model configured')));
      final saved = jsonDecode(config.readAsStringSync());
      expect(saved['defaultModel'], 'gw/acme/coder-small');
      expect(saved['connections']['gw']['credential']['key'], 'gw-key');
      expect(saved['connections']['gw']['apiKeyEnv'], isNull);
      expect(fx.requests.first['authorization'], 'Bearer gw-key');
      await t.enterText('hello');
      await t.sendEnter();
      await waitFor(t, () => agent.active == null);
      expect(
        t.terminalState,
        containsText('Hello from acme/coder-small via gw'),
      );
    }, size: const Size(110, 40)),
    skip: skip,
  );

  test(
    'Esc on the first screen leaves without saving anything',
    () => testNocterm('first run cancel', (t) async {
      final (agent, screen) = start({'HARNESS_LANG': 'en'});
      int? code;
      await t.pumpComponent(HarnessApp(screen, (c) => code = c));
      await waitFor(t, () => screen.picker?.title == 'Choose a connection');
      await t.sendEscape();
      await waitFor(t, () => code != null);
      expect(code, 0);
      expect(agent.setupCancelled, isTrue);
      expect(config.existsSync(), isFalse);
    }, size: const Size(110, 40)),
  );

  test(
    'without a locale, L switches the language on the first screen',
    () => testNocterm('first run language', (t) async {
      final (_, screen) = start({});
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await waitFor(t, () => screen.picker?.title == 'Choose a connection');
      final row = screen.picker!.options.firstWhere(
        (o) => o.value == ':language',
      );
      expect(row.label, '中文');
      await t.enterText('l');
      await waitFor(t, () => screen.picker?.title == '选择连接');
      expect(
        screen.picker!.options.firstWhere((o) => o.value == ':language').label,
        'English',
      );
      await t.sendEscape();
    }, size: const Size(110, 40)),
  );
}
