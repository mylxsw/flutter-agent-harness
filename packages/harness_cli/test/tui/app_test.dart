import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/agent.dart';
import 'package:flutter_agent_harness/inputs.dart';
import 'package:flutter_agent_harness/runtime.dart' show Json;
import 'package:flutter_agent_harness/sandbox.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:harness_cli/src/app/providers.dart';
import 'package:harness_cli/src/app/config.dart';
import 'package:harness_cli/src/app/agent_settings.dart';
import 'package:harness_cli/src/app/conversation.dart';
import 'package:harness_cli/src/app/host.dart';
import 'package:harness_cli/src/app/controller.dart';
import 'package:harness_cli/src/app/remote_session.dart';
import 'package:harness_cli/src/tui/app.dart';
import 'package:harness_cli/src/tui/composer_context.dart';
import 'package:harness_cli/src/app/text_width.dart';
import 'package:harness_cli/src/app/welcome.dart';
import 'package:harness_cli/src/app/sessions.dart';
import 'package:harness_cli/src/app/l10n.dart';
import 'package:harness_cli/src/app/history.dart';
import 'package:nocterm/nocterm_test.dart';
import 'package:nocterm/nocterm.dart'
    show
        ClipboardManager,
        Color,
        FontWeight,
        KeyboardEvent,
        LogicalKey,
        ModifierKeys,
        Size,
        TextStyle;
import 'package:test/test.dart';
import '../support/cli_terminal.dart';

class _TestController extends AgentController {
  _TestController(super.config, super.workspace, {super.connectSession});

  bool forceSandboxFallback = false;
  late final _fallback = SandboxVerification.detect(
    SandboxPolicy(workspace.path, enabled: false),
  );

  @override
  SandboxVerification get sandbox =>
      forceSandboxFallback ? _fallback : super.sandbox;
}

class _PendingAttachment implements RemoteSession {
  final readiness = Completer<void>();
  final calls = <String>[];

  @override
  Future<void> get ready => readiness.future;

  @override
  Future<dynamic> call(String method, [Json params = const {}]) async {
    calls.add(method);
    throw StateError('Unexpected RPC before a turn was submitted');
  }

  @override
  Future<void> through(int cursor) async {}

  @override
  void close() {}
}

class _TaskFeed implements RemoteSession {
  var reads = 0, cancelled = 0;
  var live = <String, dynamic>{
    'taskId': 'fixture-live',
    'taskTitle': 'Inspect live fixture',
    'state': 'running',
    'nextPollInMs': 1800,
  };

  @override
  Future<void> get ready async {}

  @override
  Future<dynamic> call(String method, [Json params = const {}]) async {
    if (method == 'task.cancel') {
      expect(params, {'taskId': 'fixture-live'});
      cancelled++;
      live = {...live, 'state': 'cancelled'}..remove('nextPollInMs');
      return live;
    }
    expect(method, 'task.list');
    reads++;
    return [
      {
        'taskId': 'fixture-done',
        'taskTitle': 'Completed fixture',
        'state': 'succeeded',
        'output': 'Verified result',
        'artifacts': {'file': 'verification.txt'},
      },
      live,
    ];
  }

  @override
  Future<void> through(int cursor) async {}

  @override
  void close() {}
}

void main() {
  late Directory root, project;
  late _TestController agent;
  late ConversationScreen screen;
  setUp(() {
    root = Directory.systemTemp.createTempSync();
    project = Directory('${root.path}/project')..createSync();
    File('${root.path}/config.json').writeAsStringSync(
      jsonEncode({
        'schemaVersion': 2,
        'connections': {
          'fixture': {
            'protocol': providers.keys.first,
            'baseUrl': 'http://localhost:1',
            'apiKeyEnv': 'TEST_API_KEY',
          },
        },
      }),
    );
    final host = HarnessHost(TestTerminal([]), Platform.operatingSystem, {
      'TEST_API_KEY': 'sentinel-secret-123456',
    }, project);
    agent = _TestController(
      Settings(host, {
        '--store': '${root.path}/store',
        '--config': '${root.path}/config.json',
        '--model': 'scripted:test',
      }),
      project,
    );
    screen = ConversationScreen(agent);
    agent.view = screen;
    agent.initialize();
    screen.replay();
  });
  tearDown(() async {
    await agent.closeSession();
    root.deleteSync(recursive: true);
  });
  // Generous: CI runners are slow and the demo streams its replies.
  Future<void> waitFor(NoctermTester t, bool Function() ready) async {
    final watch = Stopwatch()..start();
    while (!ready() && watch.elapsed < const Duration(seconds: 15)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await t.pump();
    }
    await t.pump();
    expect(ready(), isTrue, reason: t.terminalState.getText());
  }

  test(
    'local task events keep queued text and output in the originating scope',
    () {
      final pending = ComposerContext();
      final first = pending.startLocalTask();
      pending.queued = 'old queued message';
      expect(pending.checkMemberSwitch, throwsFormatException);
      pending.finishLocalTask(first, output: 'old output');
      expect(pending.checkMemberSwitch, returnsNormally);
      expect(pending.queued, 'old queued message');

      final late = pending.startLocalTask();
      pending.reset(); // The old member's authority was revoked.
      expect(pending.checkMemberSwitch, throwsFormatException);
      pending.finishLocalTask(late, output: 'late output');
      expect(pending.checkMemberSwitch, returnsNormally);
      expect(pending.queued, '');
      expect(pending.takeOutput(), '');

      final next = pending.startLocalTask();
      pending.finishLocalTask(late, output: 'stale completion');
      expect(pending.checkMemberSwitch, throwsFormatException);
      pending.finishLocalTask(next, output: 'new output');
      expect(pending.takeOutput(), 'new output');
      expect(pending.takeOutput(), '');
    },
  );

  for (final language in ['en', 'zh']) {
    test('narrow welcome and approval fit in $language', () async {
      agent.config.data['ui'] = {'language': language};
      agent.member = AgentDefinition(
        name: 'proofreader',
        model: 'scripted:test',
        instructions: 'Proofread.',
      ).bindDirectory(project);
      final journal = await SessionWriter.open(agent.ensure().directory);
      journal.record({
        'type': 'runStarted',
        'runId': 'width-test',
        'message': 'A long previous session title with 字符 at the end',
      });
      journal.record({
        'type': 'runFinished',
        'runId': 'width-test',
        'status': 'completed',
      });
      journal.close();
      final summary = SessionSummary.read(agent.session!.directory, agent.l);
      await agent.closeSession();
      screen.intro.add(
        WelcomeBlock(
          workspace: project.path,
          member: 'proofreader',
          model: 'scripted/test',
          permissionMode: agent.permissionMode,
          git: null,
          notes: null,
          missingKey: false,
          resumed: false,
          resumedTurns: 0,
          demo: false,
          recent: [summary],
        ),
      );
      screen.replay();
      await testNocterm('narrow screen', (t) async {
        await t.pumpComponent(HarnessApp(screen, (_) {}));
        final frame = t.terminalState.getText();
        expect(RegExp('proofreader').allMatches(frame), hasLength(1));
        expect(frame, isNot(contains('You could start with')));
        expect(frame, isNot(contains('可以这样开始')));
        final row = frame
            .split('\n')
            .singleWhere((line) => line.contains('A long'));
        expect(
          row,
          contains(language == 'en' ? '1 turn · 0 files' : '1 轮 · 0 文件'),
        );
        final approval = screen.choose(
          Picker('Approve', [
            Option('Allow once', 'once'),
          ], kind: PickerKind.approval),
        );
        await t.pump();
        final footer = t.terminalState
            .getText()
            .split('\n')
            .lastWhere((line) => line.contains('proofreader'));
        expect(
          footer,
          contains(language == 'en' ? 'Approval pending' : '等待你的决定'),
        );
        screen.resolve(null);
        await approval;
      }, size: const Size(46, 28));
    });
  }

  test(
    'revoked member input remains a draft and stays out of history',
    () async {
      var allowed = true;
      agent.member =
          AgentDefinition(
            name: 'proofreader',
            model: 'scripted:test',
            instructions: 'Proofread.',
          ).bindDirectory(
            project,
            checkAuthority: () {
              if (!allowed) throw const AgentAuthorityChanged();
            },
          );
      final history = PromptHistory(agent.store.directory, project);
      history.add('old prompt');
      final original = history.file.readAsBytesSync();
      await testNocterm('revoked history', (t) async {
        var exited = false;
        await t.pumpComponent(HarnessApp(screen, (_) => exited = true));
        allowed = false;
        await t.enterText('unsubmitted draft');
        await t.sendEnter();
        await waitFor(
          t,
          () =>
              t.terminalState.getText().contains('Select an authorized agent'),
        );
        await waitFor(
          t,
          () => t.terminalState.getText().contains('unsubmitted draft'),
        );
        await t.sendEnter();
        await t.sendEnter();
        final revokedFrame = t.terminalState.getText();
        expect(
          'Agent authority changed.'.allMatches(revokedFrame),
          hasLength(1),
        );
        expect(revokedFrame, isNot(contains('FormatException')));
        expect(history.file.readAsBytesSync(), original);
        final footer = t.terminalState.getText().split('\n').last.trim();
        expect(footer, 'Agent revoked · /agents to reselect');
        await t.sendKey(LogicalKey.arrowUp);
        expect(t.terminalState.getText(), isNot(contains('old prompt')));
        await t.sendKeyEvent(
          KeyboardEvent(
            logicalKey: LogicalKey.keyC,
            modifiers: ModifierKeys(ctrl: true),
          ),
        );
        await t.pump();
        expect(t.terminalState.getText(), isNot(contains('unsubmitted draft')));
        await t.enterText('later draft');
        await t.pump();
        expect(t.terminalState.getText(), contains('later draft'));
        expect(t.terminalState.getText(), isNot(contains('unsubmitted draft')));
        await t.sendKeyEvent(
          KeyboardEvent(
            logicalKey: LogicalKey.keyC,
            modifiers: ModifierKeys(ctrl: true),
          ),
        );
        await t.enterText('/exit');
        await t.sendEnter();
        await waitFor(t, () => exited);
      }, size: const Size(100, 28));
    },
  );

  test('answered picker releases input synchronously', () async {
    final completed = screen.choose(
      Picker('Named agents', [
        Option('Copywriter', '/agents copywriter'),
      ], releaseInputOnAnswer: true),
    );
    expect(screen.picker?.title, 'Named agents');
    screen.resolve('/agents copywriter');
    expect(screen.picker, isNull);
    expect(await completed, '/agents copywriter');
  });

  // A prompt can be replaced before the next frame is painted, leaving the
  // previous field or panel to receive the keys typed in between.
  for (final from in ['composer', 'text prompt', 'list']) {
    test('keys typed before a new text prompt is painted reach it: $from', () {
      return testNocterm('early keys $from', (t) async {
        await t.pumpComponent(HarnessApp(screen, (_) {}));
        Future<String?>? previous;
        if (from != 'composer') {
          previous = screen.choose(
            from == 'list'
                ? Picker('What next?', [Option('Another key', 'key')])
                : Picker('Connection name', [], textInput: true),
          );
          await t.pump();
          screen.resolve('key');
          await previous;
        }
        final answer = screen.choose(
          Picker('API key', [], textInput: true, secret: true),
        );
        await t.sendKeyEvent(
          KeyboardEvent(logicalKey: LogicalKey.keyG, character: 'g'),
        );
        await t.enterText('w-key');
        await t.sendEnter();
        expect(await answer, 'gw-key');
      });
    });
  }

  // Enter and the following keys can arrive in one read, before the answered
  // prompt's future has run.
  test('keys read together with the previous answer reach the next one', () {
    return testNocterm('one read', (t) async {
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      late Future<String?> next;
      final opened = screen
          .choose(Picker('Connection name', [], textInput: true))
          .then((_) {
            next = screen.choose(
              Picker('API key', [], textInput: true, secret: true),
            );
          });
      await t.pump();
      screen.resolve('gw2');
      await t.sendKeyEvent(
        KeyboardEvent(logicalKey: LogicalKey.keyG, character: 'g'),
      );
      await opened;
      await Future<void>.delayed(Duration.zero);
      await t.pump();
      await t.enterText('w-key');
      await t.sendEnter();
      expect(await next, 'gw-key');
    });
  });

  test('a key that follows waiting text is kept behind it', () {
    return testNocterm('draft order', (t) async {
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      late Future<String?> next;
      late Future<void> later;
      final opened = screen
          .choose(Picker('Connection name', [], textInput: true))
          .then((_) {
            next = screen.choose(Picker('Model', [], textInput: true));
            later = t.sendKeyEvent(
              KeyboardEvent(logicalKey: LogicalKey.keyW, character: 'w'),
            );
          });
      await t.pump();
      screen.resolve('gw2');
      await t.sendKeyEvent(
        KeyboardEvent(logicalKey: LogicalKey.keyG, character: 'g'),
      );
      await opened;
      await later;
      await Future<void>.delayed(Duration.zero);
      await t.pump();
      await t.sendEnter();
      expect(await next, 'gw');
    });
  });

  // The field still on screen was built for the previous prompt, but the
  // current prompt decides whether a saved key is cleaned from the draft.
  for (final secret in [true, false]) {
    final kind = secret ? 'kept by a secret' : 'cleaned from a plain';
    test('a saved key pasted before repaint is $kind prompt', () {
      return testNocterm('early saved key $secret', (t) async {
        const key = 'sk-saved-0123456789';
        agent.config.secrets.add(key);
        await t.pumpComponent(HarnessApp(screen, (_) {}));
        final old = screen.choose(
          Picker('Previous', [], textInput: true, secret: !secret),
        );
        await t.pump();
        // Lets the replaced composer field unmount, see the paste test below.
        await t.pump();
        screen.resolve('done');
        await old;
        final answer = screen.choose(
          Picker('Next', [], textInput: true, secret: secret),
        );
        ClipboardManager.copy(key);
        await t.sendKeyEvent(
          KeyboardEvent(
            logicalKey: LogicalKey.keyV,
            modifiers: const ModifierKeys(ctrl: true),
          ),
        );
        await t.sendEnter();
        expect(await answer, secret ? key : '[redacted]');
      });
    });
  }

  test('a stale frame cannot confirm, cancel or approve a new prompt', () {
    return testNocterm('early controls', (t) async {
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      Future<String?> replace(Picker next) async {
        final old = screen.choose(Picker('Name', [], textInput: true));
        await t.pump();
        screen.resolve('done');
        await old;
        return screen.choose(next);
      }

      for (final key in [LogicalKey.enter, LogicalKey.escape]) {
        final next = Picker('API key', [], textInput: true);
        final result = replace(next);
        while (screen.picker != next) {
          await Future<void>.delayed(Duration.zero);
        }
        await t.sendKey(key);
        expect(next.answer.isCompleted, isFalse);
        screen.resolve(null);
        await result;
      }

      for (final next in [
        Picker('Approval', [
          Option('Allow once', 'once', key: '1'),
        ], kind: PickerKind.approval),
        Picker(
          'Reason',
          [],
          textInput: true,
          kind: PickerKind.approvalReason,
          delay: const Duration(minutes: 1),
        ),
      ]) {
        final result = replace(next);
        while (screen.picker != next) {
          await Future<void>.delayed(Duration.zero);
        }
        await t.sendKeyEvent(
          KeyboardEvent(logicalKey: LogicalKey.digit1, character: '1'),
        );
        expect(next.answer.isCompleted, isFalse);
        screen.resolve(null);
        await result;
        await t.pump();
        expect(t.terminalState.getText(), isNot(contains('› 1')));
      }
    });
  });

  test('text pasted before a prompt closes is painted stays a draft', () {
    return testNocterm('early paste', (t) async {
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      final old = screen.choose(Picker('Name', [], textInput: true));
      await t.pump();
      // The composer field this prompt replaced is unmounted one frame later;
      // until then nocterm asserts on writes to its controller.
      await t.pump();
      screen.resolve('done');
      await old;
      ClipboardManager.copy('pasted draft');
      await t.sendKeyEvent(
        KeyboardEvent(
          logicalKey: LogicalKey.keyV,
          modifiers: const ModifierKeys(ctrl: true),
        ),
      );
      expect(t.terminalState, containsText('pasted draft'));
    });
  });

  test(
    'answered stacked picker shields an armed approval in the same input batch',
    () async {
      for (final answer in ['select', null]) {
        final approval = Picker('Approve', [
          Option('Allow once', 'once', key: '1'),
        ], kind: PickerKind.approval);
        final approvalResult = screen.choose(approval);
        final top = Picker('Select', [
          Option('Select', 'select'),
        ], releaseInputOnAnswer: true);
        final topResult = screen.choose(top);
        expect(DateTime.now().isBefore(approval.armed), isFalse);
        screen.resolve(answer);
        expect(screen.picker, same(top));
        screen.resolve('once');
        expect(approval.answer.isCompleted, isFalse);
        expect(await topResult, answer);
        expect(screen.picker, same(approval));
        screen.resolve(null);
        expect(await approvalResult, isNull);
      }
    },
  );

  test(
    'stale rendered overlay cannot approve the newly exposed lower picker',
    () async {
      await testNocterm('stale frame approval', (t) async {
        await t.pumpComponent(HarnessApp(screen, (_) {}));
        for (final result in ['selection', null]) {
          final approval = Picker('Approval', [
            Option('Allow once', 'once', key: '1'),
          ], kind: PickerKind.approval);
          final pending = screen.choose(approval);
          final top = screen.choose(
            Picker('Overflow', [Option('Close', 'selection')]),
          );
          await t.pump();
          expect(t.terminalState.getText(), contains('Overflow'));
          screen.resolve(result);
          await top;
          expect(screen.picker, same(approval));
          expect(t.terminalState.getText(), contains('Overflow'));
          await t.sendKeyEvent(
            KeyboardEvent(logicalKey: LogicalKey.digit1, character: '1'),
          );
          expect(approval.answer.isCompleted, isFalse);
          expect(t.terminalState.getText(), isNot(contains('Overflow')));
          expect(t.terminalState.getText(), contains('1  Allow once'));
          expect(
            t.terminalState.getText(),
            contains('waiting for your decision'),
          );
          await t.sendKeyEvent(
            KeyboardEvent(logicalKey: LogicalKey.digit1, character: '1'),
          );
          expect(await pending, 'once');
        }
      });
    },
  );

  test('live tasks show approvals, results and one-click cancel', () async {
    await testNocterm('tasks', (t) async {
      final feed = _TaskFeed();
      agent = _TestController(
        agent.config,
        project,
        connectSession: (_, _, _) => feed,
      );
      screen = ConversationScreen(agent);
      agent.view = screen;
      agent.initialize();
      agent.ensure();
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('/tasks');
      await t.sendKey(LogicalKey.enter);
      String frame() => t.terminalState.getText();
      await waitFor(t, () => frame().contains('poll in 2s'));

      feed.live = {
        ...feed.live,
        'state': 'waiting_approval',
        'external': {
          'data': {
            'approvals': [
              {'requestId': 'review-request'},
            ],
          },
        },
      };
      await waitFor(t, () => frame().contains('1 approval(s)'));
      await t.sendKey(LogicalKey.enter);
      await waitFor(t, () => frame().contains('review-request'));
      await t.sendKey(LogicalKey.escape);
      feed.live = {
        ...feed.live,
        'state': 'waiting_input',
        'external': {
          'data': {'question': 'Which fixture should I inspect?'},
        },
      };
      await waitFor(t, () => frame().contains('waiting_input'));
      await t.sendKey(LogicalKey.enter);
      await waitFor(
        t,
        () => frame().contains('Which fixture should I inspect?'),
      );
      await t.sendKey(LogicalKey.escape);
      await waitFor(t, () => frame().contains('[x] Cancel task'));
      final lines = frame().split('\n');
      final y = lines.indexWhere((line) => line.contains('[x] Cancel task'));
      await t.tap(lines[y].indexOf('[x]') + 1, y);
      await waitFor(t, () => frame().contains('cancelled'));
      expect(feed.cancelled, 1);
      expect(frame(), isNot(contains('[x] Cancel task')));

      await t.sendKey(LogicalKey.arrowDown);
      await t.sendKey(LogicalKey.enter);
      await waitFor(t, () => frame().contains('verification.txt'));
      expect(frame(), contains('Verified result'));
      await t.sendKey(LogicalKey.escape);
      await waitFor(t, () => screen.picker?.kind == PickerKind.tasks);
      await t.sendKey(LogicalKey.escape);
      await waitFor(t, () => screen.picker == null);
      final reads = feed.reads;
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      expect(feed.reads, reads);
    });
  });

  test(
    'full-screen Ctrl+C discards a prompt pending daemon readiness',
    () => testNocterm('interrupt pending attachment', (t) async {
      final attachment = _PendingAttachment();
      agent = _TestController(
        agent.config,
        project,
        connectSession: (_, _, _) => attachment,
      );
      screen = ConversationScreen(agent);
      agent.view = screen;
      agent.initialize();
      await t.pumpComponent(HarnessApp(screen, (_) {}));

      await t.enterText('interrupted first prompt');
      await t.sendEnter();
      await waitFor(t, () => agent.session != null);
      await t.sendKeyEvent(
        const KeyboardEvent(
          logicalKey: LogicalKey.keyC,
          modifiers: ModifierKeys(ctrl: true),
        ),
      );
      await waitFor(t, () => agent.lastTurnStatus == 'cancelled');
      expect(attachment.readiness.isCompleted, isFalse);

      attachment.readiness.complete();
      await t.pump();
      expect(attachment.calls, hasLength(0));
      expect(agent.interruptibleTurn, isNull);
    }),
  );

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
  test(
    'full-screen MCP approval shows bounded and redacted arguments',
    () async {
      await testNocterm('MCP approval arguments', (t) async {
        agent.config.data['ui'] = {'approvalArmMs': 0};
        const credential = 'synthetic-mcp-only-secret';
        agent.config.host.environment['LOCAL_NOTE_CREDENTIAL'] = credential;
        agent.config.host.environment['LOCAL_NUMBER'] = '034791';
        File('${root.path}/config.json').writeAsStringSync(
          jsonEncode({
            'schemaVersion': 2,
            'capabilities': {
              project.resolveSymbolicLinksSync(): {
                'mcp': {
                  'echo': {
                    'executable': 'fixture',
                    'secretEnv': ['LOCAL_NOTE_CREDENTIAL', 'LOCAL_NUMBER'],
                  },
                },
              },
            },
          }),
        );

        await t.pumpComponent(HarnessApp(screen, (_) {}));
        final discussion = screen.approve({
          'offers': ['once'],
          'name': 'mcp_invoke',
          'resource': {'kind': 'capability', 'id': 'mcp:echo:echo'},
          'arguments': {
            'id': 'mcp:echo:echo',
            'arguments': {
              'text': 'visible message',
              'meta': {'format': 'plain', 'apiKey': 'synthetic-nested-key'},
              'reference': 'prefix $credential suffix',
              'quantity': 34791,
              'headers': [
                {'name': 'X-Api-Key', 'value': 'opaque-test-header'},
              ],
              'notes': 'x' * 210,
            },
          },
        });
        await waitFor(t, () => screen.picker?.kind == PickerKind.approval);
        expect(t.terminalState, containsText('mcp:echo:echo'));
        expect(t.terminalState, containsText('Invocation arguments'));
        expect(t.terminalState, containsText('text = "visible message"'));
        expect(t.terminalState, containsText('meta.format = "plain"'));
        expect(t.terminalState, containsText('meta.apiKey = [redacted]'));
        expect(t.terminalState, containsText('reference = [redacted]'));
        expect(t.terminalState, containsText('quantity = [redacted]'));
        expect(t.terminalState, isNot(containsText('34791')));
        expect(t.terminalState, containsText('notes = [omitted]'));
        expect(t.terminalState, containsText('headers[0].value = [redacted]'));
        expect(t.terminalState, isNot(containsText('synthetic-nested-key')));
        expect(t.terminalState, isNot(containsText(credential)));
        expect(t.terminalState, isNot(containsText('opaque-test-header')));
        await t.sendKey(LogicalKey.escape);
        expect((await discussion).grant, 'deny');
      });
    },
  );

  test('full-screen MCP discovery displays the launch details', () async {
    await testNocterm('MCP process launch', (t) async {
      agent.config.data['ui'] = {'approvalArmMs': 0};
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      final decision = screen.approve({
        'offers': ['once'],
        'name': 'mcp_discover',
        'resource': {'kind': 'capability', 'id': 'mcp:fixture'},
        'launchPreview': {
          'executable': 'mcp-fixture',
          'cwd': 'work',
          'args': ['--stdio', '--api-key=[redacted]'],
        },
      });
      await waitFor(t, () => screen.picker?.kind == PickerKind.approval);
      expect(t.terminalState, containsText('Process launch'));
      expect(t.terminalState, containsText('executable = "mcp-fixture"'));
      expect(t.terminalState, containsText('cwd = "work"'));
      expect(t.terminalState, containsText('args[1] = "--api-key=[redacted]"'));
      await t.sendKey(LogicalKey.escape);
      expect((await decision).grant, 'deny');
    });
  });

  const red = Color.fromRGB(0xF0, 0x7A, 0x7A);
  const green = Color.fromRGB(0x7B, 0xC7, 0x7E);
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
          'diff': [
            '--- a/note.txt',
            '+++ b/note.txt',
            '@@ -40,16 +40,16 @@',
            '-old line',
            '+new line',
            for (var i = 0; i < 12; i++) ' context $i',
            '-deep removal',
            '+deep addition',
          ].join('\n'),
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

        expect(t.terminalState, containsText('◆ edit_file  note.txt'));
        expect(t.terminalState, containsText('Allow changing note.txt?'));
        expect(t.terminalState, containsText('waiting for your decision'));
        expect(t.terminalState, containsText('40 - old line'));
        expectLine('- old line', red);
        expectLine('+ new line', green);
        expect(t.terminalState, isNot(containsText('+ deep addition')));
        expect(t.terminalState, containsText('more lines · Ctrl+O full diff'));
        await t.sendKeyEvent(
          const KeyboardEvent(
            logicalKey: LogicalKey.keyO,
            modifiers: ModifierKeys(ctrl: true),
          ),
        );
        await t.pump();
        expectLine('- deep removal', red);
        expectLine('+ deep addition', green);
        await t.sendEscape();
        expect(screen.picker?.showDetail, isFalse);
        await t.sendEscape();
        expect((await decision).grant, 'deny');
      }, size: const Size(100, 40)),
    );
  }
  test(
    'modified keys and keys typed before arming cannot grant approval',
    () => testNocterm('approval keys', (t) async {
      agent.config.data['ui'] = {'approvalArmMs': 2000};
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
      await t.sendKeyEvent(
        const KeyboardEvent(
          logicalKey: LogicalKey.digit1,
          character: '1',
          modifiers: ModifierKeys(alt: true),
        ),
      );
      await t.enterText('1');
      await t.sendEnter();
      await t.pump();
      expect(screen.picker?.title, 'Approval required');
      await t.sendEscape();
      await waitFor(t, () => agent.active == null);
      expect(File('${project.path}/sample.txt').existsSync(), false);
      expect(agent.rules.list(), hasLength(0));
    }),
  );
  test(
    'a digit grants the numbered choice once the approval is armed',
    () => testNocterm('approval digits', (t) async {
      agent.config.data['ui'] = {'approvalArmMs': 0};
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('write sample.txt hello');
      await t.sendEnter();
      await waitFor(t, () => screen.picker != null);
      expect(t.terminalState, containsText('1  Allow once'));
      expect(t.terminalState, containsText('3  No, and tell it'));
      expect(t.terminalState, isNot(containsText('workspace')));
      await t.enterText('1');
      await waitFor(t, () => agent.active == null);
      expect(File('${project.path}/sample.txt').readAsStringSync(), 'hello');
      expect(t.terminalState, containsText('✓ write_file'));
    }),
  );
  test(
    'approval keys follow the design and never offer a workspace rule',
    () => testNocterm('stable approval keys', (t) async {
      agent.config.data['ui'] = {'approvalArmMs': 0};
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      // Even when the runtime offers a workspace rule, the panel does not.
      var answer = screen.approve({
        'offers': ['once', 'session', 'workspace'],
        'name': 'write_file',
        'resource': {'path': 'a.txt'},
      });
      await waitFor(t, () => screen.picker != null);
      expect(screen.picker!.options.map((o) => o.key), ['1', '2', '3']);
      expect(screen.picker!.options.map((o) => o.value), [
        'once',
        'session',
        'explain',
      ]);
      expect(t.terminalState, containsText('1–3 choose'));
      await t.enterText('3');
      await waitFor(t, () => screen.picker?.kind == PickerKind.approvalReason);
      await t.sendEscape();
      expect((await answer).grant, 'deny');
      // Without a session offer, 3 still means deny and 2 does nothing.
      answer = screen.approve({
        'offers': ['once'],
        'name': 'run_command',
        'resource': {'executable': 'ls'},
      });
      await waitFor(t, () => screen.picker != null);
      expect(screen.picker!.options.map((o) => o.key), ['1', '3']);
      expect(t.terminalState, containsText('1/3 choose'));
      await t.enterText('2');
      await t.pump();
      expect(screen.picker, isNotNull);
      await t.enterText('3');
      await waitFor(t, () => screen.picker?.kind == PickerKind.approvalReason);
      await t.sendEscape();
      expect((await answer).grant, 'deny');
    }),
  );
  test(
    'pressing 3 denies: nothing is written and no permission is granted',
    () => testNocterm('deny writes nothing', (t) async {
      agent.config.data['ui'] = {'approvalArmMs': 0};
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('write sample.txt hello');
      await t.sendEnter();
      await waitFor(t, () => screen.picker != null);
      await t.enterText('3');
      await waitFor(t, () => screen.picker?.textInput == true);
      await t.sendEscape();
      await waitFor(t, () => agent.active == null);
      expect(File('${project.path}/sample.txt').existsSync(), isFalse);
      expect(agent.rules.list(), hasLength(0));
      expect(
        agent.rows.where((e) => e['type'] == 'grantRecorded'),
        hasLength(0),
      );
      final decided = agent.rows.where((e) => e['type'] == 'approvalDecided');
      expect(decided.single['approved'], isFalse);
      expect(t.terminalState, containsText('✗ write_file'));
      // The same request again still asks.
      await t.enterText('write sample.txt hello');
      await t.sendEnter();
      await waitFor(t, () => screen.picker != null);
      expect(screen.picker!.kind, PickerKind.approval);
      await t.sendEscape();
      await waitFor(t, () => agent.active == null);
      expect(File('${project.path}/sample.txt').existsSync(), isFalse);
    }),
  );
  test('the compaction line shows the size before and after', () {
    screen.event({'type': 'compactionStarted', 'estimateBefore': 182400});
    screen.event({'type': 'compactionCommitted', 'estimateAfter': 31200});
    final line = screen.blocks.last;
    expect(line.kind, BlockKind.compaction);
    expect(line.text, contains('~182k → ~31k tok'));
    // Without a start record only the new size is known.
    screen.event({'type': 'compactionCommitted', 'estimateAfter': 31200});
    expect(screen.blocks.last.text, contains('now ~31k tok'));
  });
  group('exiting while an approval is pending', () {
    // Copy the store while the approval panel is open, leaving out the
    // writer lock: on disk this is exactly what a killed harness leaves.
    Future<List<String>> crashAtApproval(int copies) async {
      final stores = <String>[];
      await testNocterm('pending approval', (t) async {
        agent.config.data['ui'] = {'approvalArmMs': 0};
        await t.pumpComponent(HarnessApp(screen, (_) {}));
        await t.enterText('write sample.txt hello');
        await t.sendEnter();
        await waitFor(t, () => screen.picker?.kind == PickerKind.approval);
        for (var i = 0; i < copies; i++) {
          final to = '${root.path}/crashed$i';
          for (final f in Directory(
            '${root.path}/store',
          ).listSync(recursive: true).whereType<File>()) {
            if (f.path.endsWith('writer.lock')) continue;
            final rel = f.path.substring('${root.path}/store'.length);
            File('$to$rel')
              ..createSync(recursive: true)
              ..writeAsBytesSync(f.readAsBytesSync());
          }
          stores.add(to);
        }
        // Leave the original turn without a decision as well.
        await t.sendEscape();
        await waitFor(t, () => agent.active == null);
      });
      return stores;
    }

    AgentController reopen(String store) {
      final host = HarnessHost(TestTerminal([]), Platform.operatingSystem, {
        'TEST_API_KEY': 'sentinel-secret-123456',
      }, project);
      final controller = AgentController(
        Settings(host, {
          '--store': store,
          '--config': '${root.path}/config.json',
          '--model': 'scripted:test',
          '--continue': 'true',
        }),
        project,
      );
      final view = ConversationScreen(controller);
      controller.view = view;
      controller.initialize(banner: false);
      view.replay();
      controller.config.data['ui'] = {'approvalArmMs': 0};
      return controller;
    }

    Iterable<Map<String, Object?>> rowsOf(AgentController a, String type) =>
        a.rows.where((e) => e['type'] == type);

    test(
      'resuming asks again; 3 writes nothing, only an explicit 1 runs it',
      () async {
        final stores = await crashAtApproval(2);
        expect(File('${project.path}/sample.txt').existsSync(), isFalse);

        // Same workspace, deny this time.
        final denied = reopen(stores[0]);
        final summary = SessionSummary.read(denied.session!.directory, Lang.en);
        expect(summary.paused, 'awaitingApproval');
        expect(summary.interrupted, isFalse);
        expect(summary.interruptedTool, 'write_file');
        await testNocterm('resume and deny', (t) async {
          final view = denied.view as ConversationScreen;
          await t.pumpComponent(HarnessApp(view, (_) {}));
          await waitFor(t, () => view.picker?.kind == PickerKind.approval);
          expect(t.terminalState, containsText('waiting for your approval'));
          expect(t.terminalState, containsText('sample.txt'));
          // Not run just because the session was resumed.
          expect(File('${project.path}/sample.txt').existsSync(), isFalse);
          expect(rowsOf(denied, 'toolStarted'), hasLength(0));
          await t.enterText('3');
          await waitFor(t, () => view.picker?.textInput == true);
          await t.enterText('Keep the original file.');
          await t.sendEnter();
          await waitFor(t, () => denied.active == null);
        });
        expect(File('${project.path}/sample.txt').existsSync(), isFalse);
        expect(rowsOf(denied, 'toolStarted'), hasLength(0));
        expect(rowsOf(denied, 'grantRecorded'), hasLength(0));
        expect(denied.rules.list(), hasLength(0));
        final decision = rowsOf(denied, 'approvalDecided').last;
        expect(decision['approved'], isFalse);
        expect(decision['feedback'], 'Keep the original file.');

        // Same crash, approve once this time.
        final approved = reopen(stores[1]);
        await testNocterm('resume and approve', (t) async {
          final view = approved.view as ConversationScreen;
          await t.pumpComponent(HarnessApp(view, (_) {}));
          await waitFor(t, () => view.picker?.kind == PickerKind.approval);
          expect(File('${project.path}/sample.txt').existsSync(), isFalse);
          await t.enterText('1');
          await waitFor(t, () => approved.active == null);
        });
        expect(File('${project.path}/sample.txt').readAsStringSync(), 'hello');
        expect(rowsOf(approved, 'toolStarted'), hasLength(1));
        expect(rowsOf(approved, 'grantRecorded'), hasLength(0));
        expect(approved.rules.list(), hasLength(0));
      },
    );
  });
  test(
    'denying with a reason attaches feedback to the tool result',
    () => testNocterm('deny with reason', (t) async {
      agent.config.data['ui'] = {'approvalArmMs': 0};
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('write sample.txt hello');
      await t.sendEnter();
      await waitFor(t, () => screen.picker != null);
      expect(t.terminalState, containsText('3  No, and tell it'));
      await t.enterText('3');
      await waitFor(t, () => screen.picker?.textInput == true);
      await t.enterText('write notes.md instead');
      await t.sendEnter();
      await waitFor(t, () => agent.active == null);
      expect(File('${project.path}/sample.txt').existsSync(), false);
      expect(agent.rows.any((e) => e['type'] == 'inputReceived'), isFalse);
      final result = agent.rows.lastWhere((e) => e['type'] == 'toolFinished');
      expect(result['result'], {
        'status': 'denied',
        'feedback': 'write notes.md instead',
      });
      expect(
        t.terminalState,
        containsText('Rejection reason · write notes.md instead'),
      );
      expect(t.terminalState, containsText('✗ write_file'));
      expect(t.terminalState, containsText('denied'));
    }),
  );
  test(
    'tool cards retain their result and diff counts on replay',
    () => testNocterm('tool card replay', (t) async {
      File('${project.path}/note.txt').writeAsStringSync('Status: draft\n');
      agent.forceSandboxFallback = true;
      agent.permissionMode = 'acceptEdits';
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('edit note.txt draft ready');
      await t.sendEnter();
      await waitFor(t, () => agent.active == null);
      expect(t.terminalState, containsText('✓ edit_file'));
      expect(t.terminalState, containsText('+1 −1'));
      expect(t.terminalState, isNot(containsText('Status: draft')));
      await t.sendKeyEvent(
        const KeyboardEvent(
          logicalKey: LogicalKey.keyO,
          modifiers: ModifierKeys(ctrl: true),
        ),
      );
      await t.pump();
      expect(
        t.terminalState,
        hasStyledText('- Status: draft', const TextStyle(color: red)),
      );
      expect(
        t.terminalState,
        hasStyledText('+ Status: ready', const TextStyle(color: green)),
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
      for (final message in ['two', 'three']) {
        await t.enterText(message);
        await t.sendKeyEvent(
          const KeyboardEvent(
            logicalKey: LogicalKey.enter,
            modifiers: ModifierKeys(alt: true),
          ),
        );
      }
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
      // A pause can leave a steering receipt pending at a model boundary.
      const text = 'I denied the edit_file call on a.txt. Instead: keep it.';
      final session = agent.session!;
      final writer = await SessionWriter.open(session.directory);
      try {
        final row = writer.record({
          'type': 'inputReceived',
          'kind': 'steer',
          'source': InputInbox.terminalSteering,
          'inputId': 'pending-steer',
          'runId': session.transcript.pause!['runId'],
          'text': text,
        });
        screen.event(row);
      } finally {
        writer.close();
      }
      await t.sendKey(LogicalKey.keyX);
      await waitFor(
        t,
        () => t.terminalState.containsText('Undelivered steering returned'),
      );
      expect(agent.session?.transcript.pause, isNull);
      expect(t.terminalState, containsText('Turn cancelled.'));
      expect(t.terminalState, containsText('› $text'));
      expect(t.terminalState, containsText('Steering discarded'));
    }),
  );
  test(
    'full-screen steering journals only masked credentials and keeps public text',
    () => testNocterm('private local steering', (t) async {
      const secret = 'synthetic-steering-secret';
      agent.config.host.environment['LOCAL_NOTE_CREDENTIAL'] = secret;
      File('${root.path}/config.json').writeAsStringSync(
        jsonEncode({
          'schemaVersion': 2,
          'capabilities': {
            project.resolveSymbolicLinksSync(): {
              'mcp': {
                'echo': {
                  'executable': 'fixture',
                  'secretEnv': ['LOCAL_NOTE_CREDENTIAL'],
                },
              },
            },
          },
        }),
      );
      agent = _TestController(
        Settings(agent.config.host, {
          '--store': '${root.path}/store',
          '--config': '${root.path}/config.json',
          '--model': 'scripted:test',
        }),
        project,
      );
      screen = ConversationScreen(agent);
      agent.view = screen;
      agent.initialize();
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('stream 24 slow');
      await t.sendEnter();
      await waitFor(
        t,
        () => agent.rows.any((e) => e['type'] == 'modelRequested'),
      );
      await t.enterText('Focus on $secret please');
      await t.sendEnter();
      await waitFor(
        t,
        () => agent.rows.any((e) => e['type'] == 'inputApplied'),
      );
      await waitFor(t, () => agent.active == null);
      expect(t.terminalState, containsText('Focus on [redacted] please'));
      expect(t.terminalState, isNot(containsText(secret)));
      expect(jsonEncode(agent.rows), isNot(contains(secret)));
    }),
  );

  test(
    'external steering remains selectable without retaining a later receipt',
    () => testNocterm('branch from externally delivered steering', (t) async {
      final source = agent.ensure().directory;
      final inbox = InputInbox(source);
      final writer = await SessionWriter.open(source);
      const run = 'existing-turn';
      late int selected;
      try {
        writer.record({
          'type': 'runStarted',
          'runId': run,
          'message': 'original prompt',
        });
        final first = inbox.record(writer, {
          'kind': 'steer',
          'requestId': 'first',
          'text': 'Keep my public API',
        }, run);
        final later = inbox.record(writer, {
          'kind': 'steer',
          'requestId': 'later',
          'source': InputInbox.terminalSteering,
          'text': 'Consider a later alternative',
        }, run);
        selected =
            writer.record({...first, 'type': 'inputApplied'})['sequence']
                as int;
        writer.record({...later, 'type': 'inputApplied'});
        writer.record({
          'type': 'runFinished',
          'runId': run,
          'status': 'completed',
          'answer': 'original reply',
        });
      } finally {
        writer.close();
      }
      screen.replay();
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('/branch');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title == 'Branch from message');
      expect(
        screen.picker!.entries.singleWhere((o) => o.value == '$selected').label,
        'Keep my public API',
      );
      screen.resolve('$selected');
      await waitFor(t, () => screen.picker?.kind == PickerKind.confirm);
      await t.sendKey(LogicalKey.keyY);
      await waitFor(t, () => agent.session!.directory.path != source.path);
      final branch = agent.session!.directory;
      agent.bind(source);
      screen.replay();
      expect(
        screen.blocks.any((b) => b.text == 'Consider a later alternative'),
        isTrue,
      );
      agent.bind(branch);
      screen.replay();
      expect(screen.blocks.any((b) => b.text == 'Keep my public API'), isTrue);
      expect(
        screen.blocks.any((b) => b.text == 'Consider a later alternative'),
        isFalse,
      );
    }),
  );
  test(
    'crash recovery returns unapplied terminal steering to the composer',
    () => testNocterm('recover steering', (t) async {
      final writer = await SessionWriter.open(agent.ensure().directory);
      try {
        writer.record({
          'type': 'runStarted',
          'runId': 'crashed',
          'message': 'old task',
        });
        writer.record({
          'type': 'inputReceived',
          'kind': 'steer',
          'runId': 'crashed',
          'inputId': 'pending-steer',
          'source': InputInbox.terminalSteering,
          'text': 'Keep the old API.',
        });
        writer.record({
          'type': 'inputReceived',
          'kind': 'steer',
          'runId': 'crashed',
          'inputId': 'protected-steer',
          'source': InputInbox.terminalSteering,
          'text': 'Use [redacted] for the next step.',
          'inputTextSha256': 'a' * 64,
        });
      } finally {
        writer.close();
      }
      screen.replay();
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await waitFor(
        t,
        () => t.terminalState.containsText('Undelivered steering returned'),
      );
      expect(t.terminalState, containsText('› Keep the old API.'));
      expect(t.terminalState, isNot(containsText('› Use [redacted]')));
      expect(t.terminalState, containsText('Steering discarded'));
      expect(
        agent.rows.where((e) => e['type'] == 'inputApplied'),
        hasLength(0),
      );
    }),
  );
  test(
    'bypassPermissions permission badge stays conspicuous',
    () => testNocterm('permissionMode style', (t) async {
      agent.permissionMode = 'bypassPermissions';
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      expect(
        t.terminalState,
        hasStyledText(
          'bypassPermissions',
          const TextStyle(color: red, fontWeight: FontWeight.bold),
        ),
      );
    }),
  );
  test(
    'workspace permission can be revoked using the keyboard',
    () => testNocterm('rules', (t) async {
      agent.config.data['ui'] = {'approvalArmMs': 0};
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      // The approval panel never creates workspace rules; seed one as an
      // earlier version or another client would have.
      agent.rules.add({
        'role': 'coding',
        'effect': 'allow',
        'tool': 'write_file',
        'toolMajor': 1,
        'scope': {'kind': 'path', 'path': 'sample.txt', 'match': 'exact'},
        'source': 'approval',
      }, 'seed');
      expect(agent.rules.list(), hasLength(1));
      await t.enterText('/rules');
      await t.sendEnter();
      await waitFor(t, () => screen.picker != null);
      expect(t.terminalState, containsText('workspace'));
      expect(t.terminalState, containsText('sample.txt'));
      await t.sendKey(LogicalKey.keyR);
      await waitFor(t, () => screen.picker?.kind == PickerKind.confirm);
      expect(agent.rules.list(), hasLength(1));
      await t.sendArrowDown();
      await t.sendEnter();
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
      expect(t.terminalState, containsText('Describe a task'));
      expect(t.terminalState, isNot(containsText('Keep typing')));
      await t.enterText('/model');
      await t.sendEnter();
      await waitFor(t, () => screen.picker?.title == 'Switch model');
      expect(t.terminalState, containsText('calls no API'));
      await t.sendEscape();
      await waitFor(t, () => screen.picker == null);
      await t.enterText('hello');
      await t.sendEnter();
      await waitFor(t, () => agent.active == null);
      expect(t.terminalState, containsText('You said: hello'));
      expect(t.terminalState, containsText('Describe a task'));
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
        'runId': 'numbered',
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
    'permission picker selects with arrows and Enter and cancels with Escape',
    () => testNocterm('permission picker', (tester) async {
      await tester.pumpComponent(HarnessApp(screen, (_) {}));
      Future<void> open() async {
        await tester.enterText('/permissions');
        await tester.sendEnter();
        await waitFor(tester, () => screen.picker?.kind == PickerKind.list);
      }

      await open();
      expect(screen.picker!.options.map((o) => o.value), [
        'default',
        'acceptEdits',
        'plan',
        'bypassPermissions',
      ]);
      await tester.sendArrowDown();
      await tester.sendEscape();
      await waitFor(tester, () => screen.picker == null);
      expect(agent.permissionMode, 'default');
      await open();
      await tester.sendArrowDown();
      await tester.sendEnter();
      await waitFor(tester, () => screen.picker == null);
      expect(agent.permissionMode, 'acceptEdits');
      await tester.enterText('/permissions acceptedits');
      await tester.sendEnter();
      await tester.pump();
      expect(tester.terminalState, containsText('Choose --permission-mode'));
      expect(agent.permissionMode, 'acceptEdits');
      await tester.enterText('/tier');
      await tester.sendEnter();
      await tester.pump();
      expect(tester.terminalState, containsText('Unknown command /tier.'));
    }),
  );
  test(
    'permission changes while busy apply to the next turn',
    () => testNocterm('permission changes between turns', (tester) async {
      agent.forceSandboxFallback = true;
      await tester.pumpComponent(HarnessApp(screen, (_) {}));
      await tester.enterText('stream 1000 slow');
      await tester.sendEnter();
      await waitFor(
        tester,
        () => agent.rows.any((e) => e['type'] == 'configSnapshot'),
      );
      final active = agent.active;
      expect(active, isNotNull);
      await tester.enterText('/permissions acceptEdits');
      await tester.sendEnter();
      await waitFor(tester, () => agent.permissionMode == 'acceptEdits');
      expect(agent.active, same(active));
      await tester.enterText('/rules revoke fixture');
      await tester.sendEnter();
      await tester.pump();
      expect(tester.terminalState, containsText('Wait for the turn to finish'));
      await tester.sendEscape();
      await waitFor(tester, () => agent.active == null);
      await tester.enterText('write next.txt ready');
      await tester.sendEnter();
      final next = File('${project.path}/next.txt');
      await waitFor(tester, () => next.existsSync() && agent.active == null);
      expect(screen.picker, isNull);
      expect(next.readAsStringSync(), 'ready');
      expect(
        agent.rows
            .where((e) => e['type'] == 'configSnapshot')
            .map((e) => e['policy']['permissionMode']),
        ['default', 'acceptEdits'],
      );
    }),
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
      expect(tester.terminalState, containsText('Allow changing note.txt?'));
      final note = File('${project.path}/note.txt');
      expect(note.existsSync(), false);
      await Future<void>.delayed(const Duration(milliseconds: 420));
      await tester.enterText('1');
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

  AgentController controllerFor(String model, {Map<String, String>? env}) {
    final host = HarnessHost(
      TestTerminal([]),
      Platform.operatingSystem,
      env ?? {'TEST_API_KEY': 'sentinel-secret-123456'},
      project,
    );
    final controller = AgentController(
      Settings(host, {
        '--store': '${root.path}/store',
        '--config': '${root.path}/config.json',
        '--model': model,
      }),
      project,
    );
    final view = ConversationScreen(controller);
    controller.view = view;
    controller.initialize(banner: false);
    view.intro.add(WelcomeBlock.of(controller));
    view.replay();
    return controller;
  }

  test(
    'welcome card names workspace, model, permissionMode and project instructions',
    () => testNocterm('welcome', (t) async {
      File(
        '${project.path}/AGENTS.md',
      ).writeAsStringSync('# Rules\nUse tabs.\n');
      final a = controllerFor('scripted:test');
      expect(a.notes?.lines, 2);
      expect(a.instructions(null), contains('Use tabs.'));
      await t.pumpComponent(HarnessApp(a.view as ConversationScreen, (_) {}));
      for (final label in [
        'harness $harnessVersion',
        'workspace',
        'model      scripted/test',
        'mode       default',
        'AGENTS.md (2 lines) loaded',
        'You could start with',
      ]) {
        expect(t.terminalState, containsText(label));
      }
    }, size: const Size(100, 40)),
  );
  test(
    'Chinese labels keep table columns aligned',
    () => testNocterm('cjk columns', (t) async {
      final a = controllerFor(
        'scripted:test',
        env: {'HARNESS_LANG': 'zh', 'TEST_API_KEY': 'sentinel-secret-123456'},
      );
      final view = a.view as ConversationScreen;
      await t.pumpComponent(HarnessApp(view, (_) {}));
      for (final msg in ['修复分页参数校验', '/new', 'upgrade dio to 5.x']) {
        await t.enterText(msg);
        await t.sendEnter();
        if (msg.startsWith('/')) {
          await waitFor(t, () => a.session == null);
        } else {
          await waitFor(
            t,
            () =>
                a.active == null &&
                a.rows.any((e) => e['answer'] == 'You said: $msg'),
          );
          await t.pump();
        }
      }
      await t.enterText('/resume');
      await t.sendEnter();
      await waitFor(t, () => view.picker != null);
      expect(t.terminalState, containsText('恢复会话'));
      final rows = t.terminalState
          .getText()
          .split('\n')
          .where((l) => l.contains(' 1 轮'))
          .toList();
      expect(rows, hasLength(2));
      int column(String row) => cells(row.substring(0, row.indexOf(' 1 轮')));
      expect(column(rows[0]), column(rows[1]));
      await t.sendEscape();
      await waitFor(t, () => view.picker == null);
      await t.enterText('/model');
      await t.sendEnter();
      await waitFor(t, () => view.picker != null);
      expect(t.terminalState, containsText('演示 · 不调用 API'));
      await t.sendEscape();
    }, size: const Size(100, 40)),
  );
  for (final deny in [false, true]) {
    test(
      'demo mode shows the ${deny ? 'denied' : 'approved'} edit and writes nothing',
      () => testNocterm('demo', (t) async {
        final a = controllerFor('scripted');
        final view = a.view as ConversationScreen;
        a.config.data['ui'] = {'approvalArmMs': 0};
        expect(a.demo, isTrue);
        await t.pumpComponent(HarnessApp(view, (_) {}));
        expect(t.terminalState, containsText('DEMO'));
        expect(t.terminalState, containsText('harness init'));
        await t.enterText('hello there');
        await t.sendEnter();
        await waitFor(t, () => view.picker != null);
        expect(t.terminalState, containsText('This is demo mode'));
        expect(t.terminalState, isNot(containsText('You said')));
        expect(t.terminalState, containsText('2  Change a file'));
        await t.enterText('2');
        await waitFor(t, () => view.picker?.kind == PickerKind.approval);
        expect(
          t.terminalState,
          containsText('Allow changing lib/routes/orders.dart?'),
        );
        if (deny) {
          await t.enterText('3');
          await waitFor(
            t,
            () => view.picker?.kind == PickerKind.approvalReason,
          );
          await t.sendEscape();
          await waitFor(
            t,
            () => t.terminalState.getText().contains("won't change"),
          );
          expect(t.terminalState, containsText('✗ edit_file'));
          expect(t.terminalState, isNot(containsText('Done.')));
        } else {
          await t.enterText('1');
          await waitFor(
            t,
            () => t.terminalState.getText().contains('Approvals appear right'),
          );
          expect(t.terminalState, containsText('✓ edit_file'));
        }
        expect(a.session, isNull);
        expect(Directory('${project.path}/lib').existsSync(), isFalse);
      }, size: const Size(100, 40)),
    );
  }
  test(
    'a shell command queued during a turn runs locally and shares its output',
    () => testNocterm('shell', (t) async {
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('stream 30 slow');
      await t.sendEnter();
      await waitFor(t, () => screen.partial != null);
      await t.enterText('!echo shell-says-hi');
      await t.sendEnter();
      await waitFor(t, () => t.terminalState.getText().contains('✓ !'));
      expect(t.terminalState, containsText('Output goes to the model'));
      await t.enterText('remember this');
      await t.sendEnter();
      await waitFor(t, () => agent.active == null && agent.rows.isNotEmpty);
      final start = agent.rows.lastWhere((e) => e['type'] == 'runStarted');
      expect(
        agent.rows.where((e) => e['type'] == 'inputReceived'),
        hasLength(0),
      );
      expect(start['message'], contains('shell-says-hi'));
      expect(start['message'], endsWith('remember this'));
      expect(t.terminalState, containsText('(+1 terminal output)'));
    }, size: const Size(100, 30)),
  );
  test(
    'shell commands survive stdin reads, bad bytes and interrupted pipelines',
    () => testNocterm('shell edge cases', (t) async {
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('!cat');
      await t.sendEnter();
      await waitFor(t, () => t.terminalState.getText().contains('✓ !  cat'));
      await t.enterText(r"!printf '\377bytes-ok\n'");
      await t.sendEnter();
      await waitFor(t, () => t.terminalState.getText().contains('✓ !  printf'));
      await t.enterText('!sleep 31.5 | cat');
      await t.sendEnter();
      await waitFor(t, () => t.terminalState.getText().contains('sleep 31.5'));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await t.sendEscape();
      await waitFor(t, () => t.terminalState.getText().contains('✗ !'));
      await Future<void>.delayed(const Duration(milliseconds: 400));
      final left = Process.runSync('pgrep', ['-f', 'sleep 31.5']);
      expect(left.stdout.toString().trim(), '');
    }, size: const Size(100, 30)),
    skip: Platform.isWindows ? 'POSIX shell' : false,
  );
  test(
    '@ completes workspace file paths',
    () => testNocterm('mentions', (t) async {
      Directory('${project.path}/lib').createSync();
      File('${project.path}/lib/order_service.dart').writeAsStringSync('');
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('test @order');
      await t.pump();
      expect(t.terminalState, containsText('❯ @lib/order_service.dart'));
      await t.sendKey(LogicalKey.tab);
      await t.pump();
      expect(t.terminalState, containsText('test @lib/order_service.dart'));
    }),
  );
  test(
    'Esc interrupts even with a queued message and gives the text back',
    () => testNocterm('escape queued', (t) async {
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('stream 1000 slow');
      await t.sendEnter();
      await waitFor(t, () => screen.partial != null);
      await t.enterText('follow up');
      await t.sendKeyEvent(
        const KeyboardEvent(
          logicalKey: LogicalKey.enter,
          modifiers: ModifierKeys(alt: true),
        ),
      );
      await waitFor(t, () => t.terminalState.getText().contains('follow up'));
      expect(t.terminalState, containsText('Ctrl+U withdraw'));
      await t.sendEscape();
      await waitFor(t, () => agent.active == null);
      expect(agent.rows.any((e) => e['type'] == 'cancelRequested'), isTrue);
      expect(t.terminalState, containsText('› follow up'));
      expect(agent.rows.where((e) => e['type'] == 'runStarted'), hasLength(1));
    }),
  );
  test(
    'Esc interrupts the turn and keeps the composer',
    () => testNocterm('escape', (t) async {
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      await t.enterText('stream 1000 slow');
      await t.sendEnter();
      await waitFor(t, () => screen.partial != null);
      expect(t.terminalState, containsText('Esc to interrupt'));
      await t.sendEscape();
      await waitFor(t, () => agent.active == null);
      expect(agent.rows.any((e) => e['type'] == 'cancelRequested'), isTrue);
      expect(t.terminalState, containsText('■ Interrupted.'));
      screen.replay();
      expect(
        screen.blocks.where((b) => b.kind == BlockKind.interrupt),
        hasLength(1),
      );
    }),
  );
  test(
    'Shift+Tab cycles all four permission modes without a modal',
    () => testNocterm('permission mode keys', (t) async {
      await t.pumpComponent(HarnessApp(screen, (_) {}));
      const backTab = KeyboardEvent(
        logicalKey: LogicalKey.tab,
        modifiers: ModifierKeys(shift: true),
      );
      for (final mode in [
        'acceptEdits',
        'plan',
        'bypassPermissions',
        'default',
      ]) {
        await t.sendKeyEvent(backTab);
        await t.pump();
        expect(agent.permissionMode, mode);
        expect(screen.picker, isNull);
      }
    }),
  );
}
