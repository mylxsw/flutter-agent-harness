import 'dart:async';
import 'package:harness_cli/src/app/host.dart';
import 'package:test/test.dart';

/// Records what a real terminal would be told.
class FakeModes implements TerminalModes {
  final events = <String>[];
  final shown = StringBuffer();
  void Function()? interrupt;
  @override
  void raw(bool on, {void Function()? onInterrupt}) {
    events.add(on ? 'raw' : 'restored');
    interrupt = on ? onInterrupt : null;
  }

  @override
  void write(String text) => shown.write(text);
}

void main() {
  // Synthetic values only.
  const key = 'sk-synthetic-0123456789abcdef';

  late StreamController<String> keys;
  late FakeModes modes;
  late Input input;
  setUp(() {
    keys = StreamController<String>();
    modes = FakeModes();
    input = Input.chunks(keys.stream, modes);
  });
  tearDown(() => keys.close());

  Future<void> settle() => Future<void>.delayed(Duration.zero);

  test('a name and a key pasted together: the key is never echoed', () async {
    final answers = await input.session(() async {
      // Both lines arrive before either prompt reads.
      keys.add('gw\r$key\r');
      await settle();
      expect(modes.shown.toString(), isEmpty);
      final name = await input.read();
      final variable = await input.read(mask: true);
      return [name, variable];
    });
    expect(answers, ['gw', key]);
    expect(modes.shown.toString(), 'gw\n${'•' * key.length}\n');
    expect(modes.events, ['raw', 'restored']);
  });

  test('typing edits the line; escape sequences are skipped', () async {
    final answer = input.session(() => input.read());
    keys.add('GW_TOKX\x7fEN');
    keys.add('\x1b[D\x1b[200~\x1b[201~\x15GW_TOKEN\n');
    expect(await answer, 'GW_TOKEN');
    expect(modes.events, ['raw', 'restored']);
  });

  test('picker arrows work across input chunks and preserve Enter', () async {
    final moves = <int>[];
    final answer = input.read(onMove: moves.add);
    keys.add('\x1b');
    await settle();
    keys.add('[B\x1bOA\r');
    expect(await answer, '');
    expect(moves, [1, -1]);
    expect(modes.events, ['raw', 'restored']);
  });

  test('picker Escape cancels even when Enter arrives with it', () async {
    final answer = input.read(onMove: (_) => fail('Expected Escape'));
    keys.add('\x1b\r');
    expect(await answer, isNull);
    expect(modes.events, ['raw', 'restored']);
  });

  test('bare Escape cancels a picker and restores the terminal', () async {
    final answer = input.read(onMove: (_) => fail('Expected Escape'));
    keys.add('\x1b');
    expect(await answer, isNull);
    expect(modes.events, ['raw', 'restored']);
  });

  test('Ctrl+C cancels the prompt and gives the terminal back', () async {
    final answer = input.session(() => input.read(mask: true));
    keys.add(key.substring(0, 10));
    await settle();
    modes.interrupt!();
    expect(await answer, isNull);
    expect(modes.events, ['raw', 'restored']);
    expect(modes.shown.toString(), isNot(contains('sk-')));
  });

  test('Ctrl+D on an empty line ends the prompt', () async {
    final answer = input.session(() => input.read());
    keys.add('\x04');
    expect(await answer, isNull);
    expect(modes.events, ['raw', 'restored']);
  });

  test(
    'outside a setup session, lines come as the terminal edited them',
    () async {
      keys.add('hello\r\nworld\n');
      expect(await input.next(), 'hello');
      expect(await input.next(), 'world');
      expect(modes.events, isEmpty);
      expect(modes.shown.toString(), isEmpty);
    },
  );

  test('piped input is read as lines, with nothing switched', () async {
    final piped = Input(Stream.fromIterable(['GW_TOKEN', 'next']));
    expect(await piped.read(mask: true), 'GW_TOKEN');
    expect(await piped.session(() => piped.read()), 'next');
  });
}
