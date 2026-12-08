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
    final prefix = providers[provider]!.$1;
    final variable = '${prefix}_API_KEY';
    final profile = defaults(provider);
    final base =
        Platform.environment['${prefix}_BASE_URL'] ?? profile['baseUrl'];
    final model = Platform.environment['${prefix}_MODEL'] ?? profile['model'];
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
          '--permission-mode': 'acceptEdits',
          '--config': '${root.path}/config',
          '--store': '${root.path}/store',
        });
        settings.connections[provider] = {
          'protocol': provider,
          'baseUrl': base,
          'apiKeyEnv': variable,
        };
        settings.aliases['live-stream'] = {
          'model': '$provider/$model',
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
          screen.blocks.whereType<ToolBlock>().any(
            (b) => (b.diff ?? '').contains('+Status: ready'),
          ),
          isTrue,
        );
        await send('Run dart --version and report its output.');
        await until(() => screen.picker?.title == 'Approval required');
        await Future<void>.delayed(const Duration(milliseconds: 450));
        await t.enterText('1');
        await until(() => agent.active == null);
        expect(
          screen.tools.values.any(
            (b) => b.name == 'run_command' && b.state == ToolState.ok,
          ),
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
        // The last entry is the offline demo, which takes over the session.
        await until(
          () =>
              agent.profile['provider'] == 'scripted' &&
              agent.demo &&
              screen.picker == null,
        );
        expect(t.terminalState, containsText('no model calls'));
      }, size: const Size(120, 40)),
      skip: (Platform.environment[variable] ?? '').isEmpty
          ? '$variable is absent'
          : false,
    );
  }
}
