import 'dart:io';
import 'package:flutter_agent_harness/session.dart';
import 'package:harness_cli/src/app/config.dart';
import 'package:harness_cli/src/app/conversation.dart';
import 'package:harness_cli/src/app/host.dart';
import 'package:harness_cli/src/app/controller.dart';
import 'package:harness_cli/src/tui/app.dart';
import 'package:nocterm/nocterm_test.dart';
import 'package:nocterm/nocterm.dart'
    show Color, Colors, FontWeight, Size, TextStyle;
import 'package:test/test.dart';
import '../support/cli_terminal.dart';

void main() {
  late Directory root, project;
  late AgentController agent;
  late ConversationScreen screen;
  setUp(() {
    root = Directory.systemTemp.createTempSync();
    project = Directory('${root.path}/project')..createSync();
    final host = HarnessHost(TestTerminal([]), Platform.operatingSystem, {
      'TEST_API_KEY': 'sentinel-secret-123456',
    }, project);
    agent = AgentController(
      Settings(host, {
        '--store': '${root.path}/store',
        '--config': '${root.path}/config.json',
        '--model': 'scripted',
      }),
      project,
    );
    screen = ConversationScreen(agent);
    agent.view = screen;
    agent.initialize();
    screen.replay();
  });
  tearDown(() => root.deleteSync(recursive: true));
  Future<void> waitFor(NoctermTester t, bool Function() ready) async {
    for (var i = 0; i < 200 && !ready(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await t.pump();
    }
    await t.pump();
    expect(ready(), isTrue);
  }

  test(
    'a symlinked workspace can discover its own sessions and saved rules',
    () {
      final link = Link('${root.path}/alias')..createSync(project.path);
      final alias = AgentController(agent.config, Directory(link.path));
      alias.ensure();
      expect(alias.sessions, hasLength(1));
      expect(alias.workspace.path, project.resolveSymbolicLinksSync());
    },
    skip: Platform.isWindows
        ? 'Creating symlinks requires Windows developer mode.'
        : false,
  );
  for (final monochrome in [false, true]) {
    test(
      'approval diff previews in ${monochrome ? "monochrome" : "color"}',
      () => testNocterm('review proposed changes', (t) async {
        agent.config.data['ui'] = {'color': monochrome ? 'never' : 'always'};
        await t.pumpComponent(HarnessApp(screen, (_) {}));
        final decision = screen.approve({
          'offers': ['once'],
          'role': 'write',
          'name': 'edit_file',
          'resource': {'path': 'note.txt'},
          'diff':
              '-old line\n+new line\n context\n context\n context\n-deep removal\n+deep addition',
        });
        await t.pump();
        void expectLine(String text, Color color) {
          expect(t.terminalState, containsText(text));
          final styles = t.terminalState.getStyledText().where(
            (s) => s.text.contains(text),
          );
          if (monochrome) {
            expect(styles.any((s) => s.style.color != null), isFalse);
          } else {
            expect(
              t.terminalState,
              hasStyledText(text, TextStyle(color: color)),
            );
          }
        }

        expectLine('-old line', Colors.red);
        expectLine('+new line', Colors.green);
        expect(t.terminalState, isNot(containsText('+deep addition')));
        await t.sendKey(LogicalKey.keyD);
        await t.pump();
        expectLine('-deep removal', Colors.red);
        expectLine('+deep addition', Colors.green);
        await t.sendEscape();
        expect(await decision, 'deny');
      }, size: const Size(100, 40)),
    );
  }
  test(
    'modified keys and numbers cannot grant approval',
    () => testNocterm('approval keys', (t) async {
      agent.config.data['ui'] = {'approvalArmMs': 0};
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('write sample.txt private');
      await t.sendEnter();
      await waitFor(t, () => screen.picker != null);
      await t.sendKeyEvent(
        const KeyboardEvent(
          logicalKey: LogicalKey.keyA,
          modifiers: ModifierKeys(ctrl: true),
        ),
      );
      await t.enterText('1');
      await t.pump();
      expect(screen.picker?.title, 'Approval required');
      await t.sendEscape();
      await waitFor(t, () => agent.active == null);
      expect(File('${project.path}/sample.txt').existsSync(), false);
      expect(agent.rules.list(), hasLength(0));
    }),
  );
  test(
    'tool cards retain their result and diff counts on replay',
    () => testNocterm('tool card replay', (t) async {
      File('${project.path}/note.txt').writeAsStringSync('Status: draft\n');
      agent.tier = 'semi_auto';
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('edit note.txt draft ready');
      await t.sendEnter();
      await waitFor(t, () => agent.active == null);
      expect(t.terminalState, containsText('✓ edit_file'));
      expect(t.terminalState, containsText('+1 −1'));
      expect(
        t.terminalState,
        hasStyledText('-Status: draft', const TextStyle(color: Colors.red)),
      );
      expect(
        t.terminalState,
        hasStyledText('+Status: ready', const TextStyle(color: Colors.green)),
      );
      final live = screen.blocks
          .where((b) => b.kind == BlockKind.tool || b.kind == BlockKind.diff)
          .map((b) => b.text)
          .toList();
      screen.replay();
      await t.pump();
      expect(
        screen.blocks
            .where((b) => b.kind == BlockKind.tool || b.kind == BlockKind.diff)
            .map((b) => b.text),
        live,
      );
    }),
  );
  test(
    'queued prompts can be replaced and run after the active turn',
    () => testNocterm('queue', (t) async {
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('stream 8 slow');
      await t.sendEnter();
      await waitFor(t, () => screen.partial != null);
      await t.enterText('two');
      await t.sendEnter();
      await t.enterText('three');
      await t.sendEnter();
      await waitFor(
        t,
        () => agent.rows.any((e) => e['answer'] == 'You said: three'),
      );
      expect(agent.rows.any((e) => e['message'] == 'two'), false);
    }),
  );
  test(
    'scrolling away from new messages keeps the viewport anchored',
    () => testNocterm('scrollback', (t) async {
      for (var i = 0; i < 60; i++) {
        screen.notice('Message $i');
      }
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.sendKey(LogicalKey.end);
      await t.pump();
      await t.sendKey(LogicalKey.pageUp);
      await t.pump();
      screen.notice('Newest item');
      await t.pump();
      expect(t.terminalState, containsText('new lines'));
      expect(t.terminalState, isNot(containsText('Newest item')));
      await t.sendKey(LogicalKey.end);
      await t.pump();
      expect(t.terminalState, containsText('Newest item'));
    }),
  );
  test(
    'sessions filter retains only matching work and replays it',
    () => testNocterm('filter sessions', (t) async {
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      for (final msg in ['oranges', '/new', 'apples']) {
        await t.enterText(msg);
        await t.sendEnter();
        await waitFor(t, () => agent.active == null);
      }
      await t.enterText('/sessions');
      await t.sendEnter();
      await waitFor(t, () => screen.picker != null);
      await t.enterText('orange');
      await t.sendEnter();
      await waitFor(t, () => screen.picker == null);
      expect(t.terminalState, containsText('You said: oranges'));
      expect(t.terminalState, isNot(containsText('You said: apples')));
    }),
  );
  test(
    'budget pause can stop the durable turn',
    () => testNocterm('budget', (t) async {
      agent.profile['limits'] = {'turnTokens': 1};
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('hello');
      await t.sendEnter();
      await waitFor(t, () => screen.picker != null);
      expect(t.terminalState, containsText('token budget reached'));
      await t.sendKey(LogicalKey.keyX);
      await waitFor(t, () => agent.session?.transcript.pause == null);
      expect(t.terminalState, containsText('Turn cancelled.'));
    }),
  );
  test(
    'YOLO permission badge stays conspicuous',
    () => testNocterm('tier style', (t) async {
      agent.tier = 'yolo';
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      expect(
        t.terminalState,
        hasStyledText(
          'YOLO',
          const TextStyle(
            color: Colors.red,
            reverse: true,
            fontWeight: FontWeight.bold,
          ),
        ),
      );
    }),
  );
  test(
    'workspace permission can be revoked using the keyboard',
    () => testNocterm('rules', (t) async {
      agent.config.data['ui'] = {'approvalArmMs': 0};
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('write sample.txt draft');
      await t.sendEnter();
      await waitFor(t, () => screen.picker != null);
      await t.sendKey(LogicalKey.keyA);
      await waitFor(t, () => agent.active == null);
      expect(agent.rules.list(), hasLength(1));
      await t.enterText('/rules');
      await t.sendEnter();
      await waitFor(t, () => screen.picker != null);
      expect(t.terminalState, containsText('workspace'));
      expect(t.terminalState, containsText('sample.txt'));
      await t.sendKey(LogicalKey.keyR);
      await t.pump();
      await t.sendKey(LogicalKey.keyY);
      await waitFor(t, () => agent.rules.list().isEmpty);
    }),
  );
  test(
    'escape leaves a question paused until Enter reopens it',
    () => testNocterm('defer question', (t) async {
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('ask Pick|red,blue');
      await t.sendEnter();
      await waitFor(t, () => screen.picker != null);
      await t.sendEscape();
      await waitFor(t, () => agent.active == null);
      expect(screen.picker, isNull);
      expect(t.terminalState, containsText('Paused: waiting for your answer'));
      await t.sendEnter();
      await waitFor(t, () => screen.picker != null);
      await t.sendEnter();
      await waitFor(
        t,
        () => agent.session?.transcript.pause == null && agent.active == null,
      );
    }),
  );
  test(
    'questions accept an arrow-key choice and free text',
    () => testNocterm('questions', (t) async {
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('ask Pick a color|red,blue');
      await t.sendEnter();
      await waitFor(t, () => screen.picker != null);
      await t.sendArrowDown();
      await t.sendEnter();
      await waitFor(t, () => agent.active == null);
      expect(t.terminalState, containsText('You chose blue'));
      await t.enterText('ask What is your name?');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.textInput == true);
      await t.enterText('Ada');
      await t.sendEnter();
      await waitFor(t, () => agent.active == null);
      expect(t.terminalState, containsText('Hello, Ada'));
    }),
  );
  test(
    'history survives a fresh conversation without exposing credentials',
    () => testNocterm('history', (t) async {
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('remember sentinel-secret-123456');
      await t.sendEnter();
      await waitFor(t, () => agent.active == null);
      final files = Directory(
        '${root.path}/store/history',
      ).listSync().whereType<File>().where((f) => f.path.endsWith('.jsonl'));
      expect(files.single.readAsStringSync(), contains('[redacted]'));
      expect(
        files.single.readAsStringSync(),
        isNot(contains('sentinel-secret-123456')),
      );
    }),
  );
  test(
    'cancelling an active turn records the request and keeps the composer usable',
    () => testNocterm('cancel', (t) async {
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('stream 1000 slow');
      await t.sendEnter();
      await waitFor(t, () => screen.partial != null);
      await t.sendKeyEvent(
        const KeyboardEvent(
          logicalKey: LogicalKey.keyC,
          modifiers: ModifierKeys(ctrl: true),
        ),
      );
      await waitFor(t, () => agent.active == null);
      expect(agent.rows.any((e) => e['type'] == 'cancelRequested'), isTrue);
      expect(t.terminalState, containsText('Ask harness to read'));
      expect(t.terminalState, isNot(containsText('Type to queue a follow-up')));
      await t.enterText('/model');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title == 'Select model');
      await t.sendKey(LogicalKey.end);
      await t.sendEnter();
      await t.enterText('hello');
      await t.sendEnter();
      await waitFor(t, () => agent.active == null);
      expect(t.terminalState, containsText('You said: hello'));
      expect(t.terminalState, containsText('Ask harness to read'));
    }),
  );
  test(
    'ordered Markdown keeps its numbers during streaming and replay',
    () => testNocterm('numbered Markdown', (t) async {
      const first = '3. first\n1. **second**';
      const rest =
          '\n   - nested bullet\n1. third\n\n- plain bullet\n\n```text\n8. literal code\n```';
      final row = {
        'type': 'modelResponded',
        'kind': 'answer',
        'text': first + rest,
      };
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      screen.delta(first);
      await waitFor(t, () => t.terminalState.getText().contains('first'));
      expect(t.terminalState, containsText('3. first'));
      expect(t.terminalState, containsText('4. second'));
      screen.delta(rest);
      screen.event(row);
      await t.pump();
      void expectAnswer() {
        for (final line in [
          '3. first',
          '4. second',
          '5. third',
          '• nested bullet',
          '• plain bullet',
          '8. literal code',
        ]) {
          expect(t.terminalState, containsText(line));
        }
        expect(t.terminalState, isNot(containsText('```')));
      }

      expectAnswer();
      final writer = await SessionWriter.open(agent.ensure().directory);
      try {
        writer.record(row);
      } finally {
        writer.close();
      }
      screen.replay();
      await t.pump();
      expectAnswer();
    }, size: const Size(90, 40)),
  );
  test('terminal normalization cannot reveal a credential', () {
    expect(screen.clean('sentinel-\x1b[2Jsecret-123456'), '[redacted]');
    expect(screen.clean('broken \ud800'), 'broken \ufffd');
  });
  test('split credentials stay private while the response streams', () {
    screen.delta('Before sentinel-');
    expect(screen.partial!.text, 'Before ');
    screen.delta('secret-123456 after');
    expect(screen.partial!.text, 'Before [redacted] after');
  });
  test(
    'composer redacts a typed credential before painting',
    () => testNocterm('secret entry', (tester) async {
      await tester.pumpComponent(HarnessApp(screen, (_) {}));
      await tester.enterText('sentinel-secret-123456');
      expect(tester.terminalState, containsText('[redacted]'));
      expect(
        tester.terminalState,
        isNot(containsText('sentinel-secret-123456')),
      );
    }),
  );
  test(
    'idle interrupt clears input then requires two presses',
    () => testNocterm('idle interrupt', (tester) async {
      int? code;
      await tester.pumpComponent(
        HarnessApp(screen, (value) {
          code = value;
        }),
      );
      const interrupt = KeyboardEvent(
        logicalKey: LogicalKey.keyC,
        modifiers: ModifierKeys(ctrl: true),
      );
      await tester.enterText('draft');
      await tester.sendKeyEvent(interrupt);
      expect(tester.terminalState, isNot(containsText('draft')));
      await tester.sendKeyEvent(interrupt);
      expect(code, isNull);
      expect(tester.terminalState, containsText('again'));
      await tester.sendKeyEvent(interrupt);
      expect(code, 0);
    }),
  );
  test(
    'layout and tier picker',
    () => testNocterm(
      'first frame names workspace, permissions and composer status',
      (tester) async {
        await tester.pumpComponent(HarnessApp(screen, (_) {}));
        for (final label in ['project', 'SAFE', 'Ready', 'no sandbox']) {
          expect(tester.terminalState, containsText(label));
        }
        await tester.enterText('/tier');
        await tester.sendEnter();
        await tester.pump();
        expect(tester.terminalState, containsText('Permission tier'));
        await tester.sendArrowDown();
        await tester.sendEnter();
        await tester.pump();
        expect(agent.tier, 'semi_auto');
      },
    ),
  );
  test(
    'approval',
    () => testNocterm('approval by keyboard writes only after choosing once', (
      tester,
    ) async {
      await tester.pumpComponent(HarnessApp(screen, (_) {}));
      await tester.enterText('write note.txt hello');
      await tester.sendEnter();
      for (var i = 0; i < 100 && screen.picker == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
      }
      await tester.pump();
      expect(
        screen.picker?.title,
        'Approval required',
        reason: agent.rows.map((e) => e['type']).join(', '),
      );
      expect(tester.terminalState, containsText('Approval required'));
      final note = File('${project.path}/note.txt');
      expect(note.existsSync(), false);
      await Future<void>.delayed(const Duration(milliseconds: 420));
      await tester.sendKey(LogicalKey.keyY);
      for (var i = 0; i < 100 && agent.active != null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
      }
      expect(note.readAsStringSync(), 'hello');
      expect(
        Session.history(
          agent.session!.directory,
        ).where((e) => e['type'] == 'approvalDecided').single['grant'],
        'once',
      );
    }),
  );
}
