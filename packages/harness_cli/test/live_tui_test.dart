@Tags(['live'])
@Timeout(Duration(minutes: 8))
library;

import 'dart:io';
import 'package:harness_cli/harness_cli.dart';
import 'package:harness_cli/src/app/config.dart';
import 'package:harness_cli/src/app/controller.dart';
import 'package:harness_cli/src/app/conversation.dart';
import 'package:harness_cli/src/app/providers.dart';
import 'package:harness_cli/src/tui/app.dart';
import 'package:nocterm/nocterm.dart' show Size;
import 'package:nocterm/nocterm_test.dart';
import 'package:test/test.dart';
import 'support/cli_terminal.dart';

void main() {
  for (final provider in providers.keys) {
    final profile = defaults(provider, Platform.environment);
    final variable = profile['apiKeyEnv'];
    test(
      '$provider edits, asks and cancels through the terminal UI',
      () => testNocterm('live conversation', (t) async {
        final root = Directory.systemTemp.createTempSync();
        addTearDown(() => root.deleteSync(recursive: true));
        final work = Directory('${root.path}/project')..createSync();
        final note = File('${work.path}/note.txt')
          ..writeAsStringSync('Status: draft\n');
        final host = HarnessHost(
          TestTerminal([]),
          Platform.operatingSystem,
          Platform.environment,
          work,
        );
        final settings = Settings(host, {
          '--profile': 'live-stream',
          '--tier': 'semi_auto',
          '--config': '${root.path}/config',
          '--store': '${root.path}/store',
        });
        // Keep the gateway URL and key in the environment.
        settings.profiles['live-stream'] = {
          'provider': provider,
          'model': profile['model'],
          'stream': true,
        };
        final agent = AgentController(settings, work);
        final screen = ConversationScreen(agent);
        agent.view = screen;
        agent.initialize();
        screen.replay();
        await t.pumpComponent(HarnessApp(screen, (_) {}));
        Future<void> send(String text) async {
          await t.enterText(text);
          await t.sendEnter();
        }

        Future<void> until(bool Function() ready) async {
          final watch = Stopwatch()..start();
          while (!ready() && watch.elapsed < const Duration(minutes: 2)) {
            await Future<void>.delayed(const Duration(milliseconds: 40));
            await t.pump();
          }
          await t.pump();
          expect(ready(), isTrue);
        }

        await send(
          'Change draft to ready in note.txt. Keep the final newline. Show the resulting file in a fenced code block.',
        );
        await until(() => agent.active == null);
        expect(note.readAsStringSync(), 'Status: ready\n');
        expect(
          screen.blocks.any(
            (b) =>
                b.kind == BlockKind.diff && b.text.contains('+Status: ready'),
          ),
          isTrue,
        );
        await send('Run dart --version and report its output.');
        await until(() => screen.picker?.title == 'Approval required');
        await Future<void>.delayed(const Duration(milliseconds: 450));
        await t.sendKey(LogicalKey.keyY);
        await until(() => agent.active == null);
        expect(
          screen.tools.values.any((b) => b.text.contains('exit 0')),
          isTrue,
        );
        await send(
          'Use ask_user to ask which color I prefer, with choices red and blue.',
        );
        await until(
          () =>
              screen.picker?.options.any(
                (o) => o.label.toLowerCase().contains('blue'),
              ) ==
              true,
        );
        final choice = screen.picker!;
        while (!choice.options[choice.selected].label.toLowerCase().contains(
          'blue',
        )) {
          await t.sendArrowDown();
        }
        await t.sendEnter();
        await until(() => agent.active == null);
        await send('Count from 1 to 300, one number per line.');
        await until(
          () => screen.partial?.text.isNotEmpty == true && agent.active != null,
        );
        expect(agent.profile['stream'], isTrue);
        await t.sendKeyEvent(
          const KeyboardEvent(
            logicalKey: LogicalKey.keyC,
            modifiers: ModifierKeys(ctrl: true),
          ),
        );
        await until(() => agent.active == null);
        expect(
          agent.rows.lastWhere((r) => r['type'] == 'runFinished')['status'],
          'cancelled',
        );
        await send('/model');
        await until(() => screen.picker != null);
        await t.sendKey(LogicalKey.end);
        await t.sendEnter();
        await until(
          () =>
              agent.profile['provider'] == 'scripted' &&
              screen.picker == null &&
              t.terminalState.getText().contains('Ctrl+C exit'),
        );
        await send('hello');
        await until(
          () => agent.rows.any(
            (r) => r['type'] == 'runStarted' && r['message'] == 'hello',
          ),
        );
        await until(
          () =>
              agent.active == null &&
              agent.rows.any(
                (r) =>
                    r['type'] == 'runFinished' &&
                    r['answer'] == 'You said: hello',
              ),
        );
        expect(t.terminalState, containsText('You said: hello'));
      }, size: const Size(120, 40)),
      skip: (Platform.environment[variable] ?? '').isEmpty
          ? '$variable is absent'
          : false,
    );
  }
}
