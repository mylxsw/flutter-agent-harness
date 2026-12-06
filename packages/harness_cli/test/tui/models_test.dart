import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:harness_cli/src/app/config.dart';
import 'package:harness_cli/src/app/controller.dart';
import 'package:harness_cli/src/app/conversation.dart';
import 'package:harness_cli/src/app/host.dart';
import 'package:harness_cli/src/app/providers.dart';
import 'package:harness_cli/src/tui/app.dart';
import 'package:harness_cli/src/tui/run_tui.dart' show quietly;
import 'package:nocterm/nocterm.dart' show Size;
import 'package:nocterm/nocterm_test.dart';
import 'package:test/test.dart';
import '../../tool/model_fixture.dart';
import '../support/cli_terminal.dart';

const shaped = 'SYNTHETIC_SHAPED_KEY_1234';
const acme = 'ACMESYNTHETICAUTHVALUE42';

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
      // A synthetic credential shaped like a variable name.
      'SHAPED_TOKEN': shaped,
      // A custom variable no connection uses yet, with no _TOKEN-like
      // suffix, so nothing registers its value as a secret in advance.
      'ACME_AUTH': acme,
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
    'a custom ID can be used on another connection, chosen from a list',
    () => testNocterm('other connection', (t) async {
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      expect(agent.using, 'corp');
      await t.enterText('/model');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title == 'Switch model');
      await t.enterText('brand-x');
      // No match: the current connection is named, and the others offered.
      expect(t.terminalState, containsText('brand-x on corp'));
      expect(t.terminalState, containsText('Use on another connection…'));
      await t.sendKey(LogicalKey.arrowDown);
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title == 'Use brand-x on…');
      expect(t.terminalState, containsText('gw'));
      await t.sendEnter();
      await waitFor(t, () => screen.picker == null);
      expect(agent.modelName, 'gw/brand-x');
      expect(saved()['favorites'], ['gw/brand-x']);
      await t.enterText('hello');
      await t.sendEnter();
      await waitFor(t, () => agent.active == null);
      expect(t.terminalState, containsText('Hello from brand-x via gw'));
      final chat = fx.requests.where((r) => r['method'] == 'POST').single;
      expect(chat['path'], '/gw/v1/chat/completions');
      expect(chat['authorization'], 'Bearer gw-key');
    }, size: const Size(110, 40)),
    skip: skip,
  );

  test(
    'Ctrl+Enter uses a custom ID once; Shift+Ctrl+P cycles backwards',
    () => testNocterm('once and reverse', (t) async {
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('/model');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title == 'Switch model');
      await t.enterText('corp/one-off');
      await t.sendKeyEvent(
        KeyboardEvent(
          logicalKey: LogicalKey.enter,
          modifiers: const ModifierKeys(ctrl: true),
        ),
      );
      await waitFor(t, () => screen.picker == null);
      expect(agent.modelName, 'corp/one-off');
      expect(saved()['favorites'] ?? [], hasLength(0));

      final c = jsonDecode(config.readAsStringSync());
      c['favorites'] = [
        'gw/acme/coder-small',
        'gw/acme/coder-large',
        'corp/corp-a',
      ];
      config.writeAsStringSync(jsonEncode(c));
      agent.config.data['favorites'] = c['favorites'];
      Future<void> shiftCtrlP() => t.sendKeyEvent(
        KeyboardEvent(
          logicalKey: LogicalKey.keyP,
          modifiers: const ModifierKeys(ctrl: true, shift: true),
        ),
      );
      await ctrl(t, LogicalKey.keyP);
      await t.pump();
      expect(agent.modelName, 'gw/acme/coder-small');
      await shiftCtrlP();
      await t.pump();
      expect(agent.modelName, 'corp/corp-a');
      // The position shows in the status bar for a moment.
      expect(t.terminalState, containsText('★ 3/3'));
      expect(t.terminalState, containsText('Shift+Ctrl+P previous'));
      await shiftCtrlP();
      await t.pump();
      expect(agent.modelName, 'gw/acme/coder-large');
    }, size: const Size(110, 40)),
    skip: skip,
  );

  test(
    'models released over a year ago fold under one row that opens them',
    () => testNocterm('older', (t) async {
      final c = jsonDecode(config.readAsStringSync());
      c['connections']['old'] = {
        'protocol': 'openai',
        'baseUrl': fx.url('/old/v1'),
      };
      config.writeAsStringSync(jsonEncode(c));
      agent.config.connections['old'] = c['connections']['old'];
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('/provider old');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title == 'Switch model');
      // /provider opens the list at that connection's group.
      expect(
        screen.picker!.options[screen.picker!.selected].data,
        'old/acme/next',
      );
      final rows = screen.picker!.options;
      expect(rows[screen.picker!.selected + 1].value, 'expand old');
      expect(
        rows[screen.picker!.selected + 1].label,
        contains('2 older models'),
      );
      expect(rows.map((o) => o.data), isNot(contains('old/acme/legacy-1')));
      await t.sendKey(LogicalKey.arrowDown);
      await t.sendEnter();
      await waitFor(
        t,
        () => t.terminalState.getText().contains('old/acme/legacy-1'),
      );
      expect(
        screen.picker!.options.map((o) => o.data),
        contains('old/acme/legacy-2'),
      );
      await t.sendEscape();
      await waitFor(t, () => screen.picker == null);
      // Searching finds folded models without opening the group.
      await t.enterText('/model');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title == 'Switch model');
      await t.enterText('legacy-2');
      expect(t.terminalState, containsText('old/acme/legacy-2'));
      await t.sendEscape();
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
      // After adding a connection its models are checked into the
      // favorites, several at a time; the first one checked is used.
      await waitFor(
        t,
        () => screen.picker?.title == 'Add models from local to favorites',
      );
      expect(screen.picker!.multi, isTrue);
      // Ollama's /api/show supplied the context length.
      expect(t.terminalState, containsText('41k'));
      await t.sendKey(LogicalKey.space);
      await t.pump();
      expect(t.terminalState, containsText('☑ qwen3:14b'));
      expect(t.terminalState, containsText('1 checked'));
      await t.sendEnter();
      await waitFor(t, () => screen.picker == null);
      expect(agent.modelName, 'local/qwen3:14b');
      expect(saved()['favorites'], contains('local/qwen3:14b'));
      expect(t.terminalState, containsText('Added 1 to favorites'));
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

  test(
    'the /connect checklist shows filtered models on a row or Ctrl+H; Backspace stays Backspace',
    () => testNocterm('show all', (t) async {
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('/connect');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.textInput == true);
      await t.enterText(fx.url('/gw/v1'));
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title == 'Protocol');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title.contains('name') == true);
      await t.enterText('gw2');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title.contains('API key') == true);
      await t.enterText('GW_TOKEN');
      await t.sendEnter();
      await waitFor(
        t,
        () => screen.picker?.title == 'Add models from gw2 to favorites',
      );
      expect(t.terminalState, containsText('▾ Show all 4'));
      expect(t.terminalState, containsText('2 hidden'));
      expect(t.terminalState, isNot(containsText('acme/chat-notools')));
      // Backspace edits the search; it never toggles the list.
      await t.enterText('zz');
      await t.sendKey(LogicalKey.backspace);
      await t.sendKey(LogicalKey.backspace);
      await t.pump();
      expect(screen.picker!.filter, '');
      expect(t.terminalState, isNot(containsText('acme/chat-notools')));
      // Ctrl+H, where the terminal tells it apart.
      await ctrl(t, LogicalKey.keyH);
      await waitFor(
        t,
        () => t.terminalState.getText().contains('acme/chat-notools'),
      );
      expect(t.terminalState, containsText('no tool calls'));
      expect(t.terminalState, containsText('text-embedding-3-small'));
      expect(t.terminalState, containsText('▴ Filter again'));
      await t.sendKey(LogicalKey.arrowUp);
      await t.sendKey(LogicalKey.arrowUp);
      expect(
        screen.picker!.options[screen.picker!.selected].value,
        'gw2/acme/chat-notools',
      );
      await t.sendKey(LogicalKey.space);
      await t.pump();
      expect(t.terminalState, containsText('1 checked'));
      // The visible row folds the list again; a checked model stays.
      await t.sendKey(LogicalKey.arrowDown);
      await t.sendKey(LogicalKey.arrowDown);
      expect(screen.picker!.options[screen.picker!.selected].value, ':all');
      await t.sendEnter();
      await waitFor(
        t,
        () => t.terminalState.getText().contains('▾ Show all 4'),
      );
      expect(t.terminalState, isNot(containsText('text-embedding-3-small')));
      expect(t.terminalState, containsText('☑ acme/chat-notools'));
      // And it opens the list again.
      await t.sendEnter();
      await waitFor(
        t,
        () => t.terminalState.getText().contains('text-embedding-3-small'),
      );
      await t.sendKey(LogicalKey.arrowUp);
      await t.sendEnter();
      await waitFor(t, () => screen.picker == null);
      expect(saved()['favorites'], ['gw2/acme/chat-notools']);
    }, size: const Size(110, 40)),
    skip: skip,
  );

  test(
    'a check marks a model verified until → on its group changes the connection',
    () => testNocterm('verified', (t) async {
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      Option row() =>
          screen.picker!.options.firstWhere((o) => o.data == 'corp/corp-a');
      await t.enterText('/model');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title == 'Switch model');
      expect(row().cells.last, contains('unchecked'));
      expect(t.terminalState, containsText('unchecked'));
      expect(screen.picker!.options[screen.picker!.selected], row());
      await t.sendKey(LogicalKey.arrowRight);
      await waitFor(t, () => screen.picker?.title == 'corp/corp-a');
      expect(screen.picker!.subtitle, contains('unchecked'));
      while (screen.picker!.options[screen.picker!.selected].value != 'check') {
        await t.sendKey(LogicalKey.arrowDown);
      }
      expect(fx.requests.where((r) => r['method'] == 'POST'), hasLength(0));
      await t.sendEnter();
      await waitFor(
        t,
        () =>
            screen.picker?.title == 'corp/corp-a' &&
            screen.picker!.subtitle.contains('verified'),
      );
      expect(screen.picker!.subtitle, isNot(contains('unchecked')));
      expect(fx.requests.where((r) => r['method'] == 'POST'), hasLength(1));
      await t.sendEscape();
      await waitFor(t, () => screen.picker?.title == 'Switch model');
      expect(row().cells.last, contains('verified'));
      expect(row().cells.last, isNot(contains('unchecked')));
      // The group title above it opens the connection's settings with →.
      await t.sendKey(LogicalKey.arrowUp);
      final group = screen.picker!.options[screen.picker!.selected];
      expect(group.group, isTrue);
      expect(group.value, '/connection corp');
      await t.sendKey(LogicalKey.arrowRight);
      await waitFor(t, () => screen.picker?.title == 'Connection corp');
      while (screen.picker!.options[screen.picker!.selected].value !=
          'apiKeyEnv') {
        await t.sendKey(LogicalKey.arrowDown);
      }
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.textInput == true);
      await t.enterText('CORP_TOKEN2');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title == 'Connection corp');
      await t.sendEscape();
      await waitFor(t, () => screen.picker?.title == 'Switch model');
      expect(saved()['connections']['corp']['apiKeyEnv'], 'CORP_TOKEN2');
      // The check no longer applies to the changed connection.
      expect(row().cells.last, contains('unchecked'));
      expect(
        screen.picker!.options[screen.picker!.selected].value,
        '/connection corp',
      );
      await t.sendEscape();
    }, size: const Size(110, 40)),
    skip: skip,
  );

  test(
    'a key pasted into a variable-name prompt is masked before it is submitted',
    () => testNocterm('masked variable', (t) async {
      // Synthetic, and not in the environment, so plain redaction cannot
      // know it.
      const pasted = 'sk-typo-synthetic-9999888877776666';
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('/connect');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.textInput == true);
      await t.enterText(fx.url('/gw/v1'));
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title == 'Protocol');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title.contains('name') == true);
      await t.enterText('gw2');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title.contains('API key') == true);
      expect(screen.picker!.variable, isTrue);
      await t.enterText(pasted);
      await t.pump();
      expect(t.terminalState, isNot(containsText(pasted)));
      expect(t.terminalState, isNot(containsText('sk-typo')));
      expect(t.terminalState, containsText('•' * 8));
      await t.sendEnter();
      await waitFor(
        t,
        () => t.terminalState.getText().contains('looks like a key'),
      );
      expect(t.terminalState, isNot(containsText(pasted)));
      expect(screen.blocks.map((b) => b.text).join(), isNot(contains(pasted)));
      // A variable name is masked as well while typed, then accepted.
      await waitFor(t, () => screen.picker?.variable == true);
      await t.enterText('GW_TOKEN');
      await t.pump();
      expect(t.terminalState, containsText('•' * 8));
      await t.sendEnter();
      await waitFor(
        t,
        () => screen.picker?.title == 'Add models from gw2 to favorites',
      );
      await t.sendEscape();
      await waitFor(t, () => screen.picker == null);
      expect(config.readAsStringSync(), isNot(contains(pasted)));
    }, size: const Size(110, 40)),
    skip: skip,
  );

  test(
    'the full-screen UI discards print, such as nocterm paste debugging',
    () async {
      final printed = <String>[];
      await runZoned(
        () => quietly(() async {
          print('[DEBUG] InputParser: Pasted text: "sk-synthetic"');
        }),
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => printed.add(line),
        ),
      );
      expect(printed, hasLength(0));
    },
    // The shared setUp builds an OpenAI-style configuration.
    skip: skip,
  );

  test(
    'a registered key shaped like a variable name is masked and refused',
    () => testNocterm('shaped key', (t) async {
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('/connect');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.textInput == true);
      await t.enterText(fx.url('/gw/v1'));
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title == 'Protocol');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title.contains('name') == true);
      await t.enterText('gw2');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title.contains('API key') == true);
      for (final ch in shaped.split('')) {
        await t.enterText(ch);
        // No prefix of it is ever painted.
        expect(t.terminalState, isNot(containsText('SYNTH')));
      }
      expect(t.terminalState, isNot(containsText(shaped)));
      await t.sendEnter();
      await waitFor(
        t,
        () => t.terminalState.getText().contains('looks like a key'),
      );
      expect(t.terminalState, isNot(containsText(shaped)));
      await waitFor(t, () => screen.picker?.variable == true);
      await t.sendEscape();
      await waitFor(t, () => screen.picker == null);
      expect(config.readAsStringSync(), isNot(contains(shaped)));
    }, size: const Size(110, 40)),
    skip: skip,
  );

  test(
    'an unregistered key shaped like a name is never painted, in any frame',
    () => testNocterm('acme', (t) async {
      expect(agent.config.secrets, isNot(contains(acme)));
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('/connect');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.textInput == true);
      await t.enterText(fx.url('/old/v1'));
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title == 'Protocol');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title.contains('name') == true);
      await t.enterText('acme');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title.contains('API key') == true);
      for (var i = 0; i < acme.length; i++) {
        await t.enterText(acme[i]);
        await t.pump();
        final frame = t.terminalState.getText();
        // Every prefix long enough to be told from other text on screen.
        for (var n = 3; n <= i + 1; n++) {
          expect(frame, isNot(contains(acme.substring(0, n))), reason: '$n');
        }
        expect(frame, contains('•' * (i + 1)));
      }
      await t.sendEnter();
      await waitFor(
        t,
        () => t.terminalState.getText().contains('looks like a key'),
      );
      expect(t.terminalState, isNot(containsText(acme.substring(0, 3))));
      // The variable's own name is a valid answer and is saved.
      await waitFor(t, () => screen.picker?.variable == true);
      for (final ch in 'ACME_AUTH'.split('')) {
        await t.enterText(ch);
        await t.pump();
        expect(t.terminalState, isNot(containsText('ACME_')));
      }
      await t.sendEnter();
      await waitFor(
        t,
        () => saved()['connections']?['acme']?['apiKeyEnv'] == 'ACME_AUTH',
      );
      expect(config.readAsStringSync(), isNot(contains(acme)));
    }, size: const Size(110, 40)),
    skip: skip,
  );
}
