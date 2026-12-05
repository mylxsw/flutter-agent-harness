import 'package:harness_cli/src/app/mode.dart';
import 'package:test/test.dart';

void main() {
  test('only an interactive conversation selects the terminal UI', () {
    for (final tty in [false, true]) {
      for (final output in [false, true]) {
        for (final plain in [false, true]) {
          for (final mode in ['auto', 'plain']) {
            for (final term in ['xterm', 'dumb']) {
              expect(
                useTui(tty, output, plain, mode, term),
                tty && output && !plain && mode == 'auto' && term != 'dumb',
              );
            }
          }
        }
      }
    }
  });
}
