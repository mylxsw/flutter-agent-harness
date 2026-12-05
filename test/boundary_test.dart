import 'dart:io';
import 'package:test/test.dart';

void main() {
  test('terminal executable belongs exclusively to harness_cli', () {
    expect(
      File('pubspec.yaml').readAsStringSync(),
      isNot(contains('executables:')),
    );
    expect(File('packages/harness_cli/bin/harness.dart').existsSync(), isTrue);
    expect(
      File('pubspec.lock').readAsStringSync(),
      isNot(contains('  nocterm:')),
    );
  });
}
