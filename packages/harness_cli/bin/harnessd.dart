import 'dart:io';

import 'package:harness_cli/harness_cli.dart';

Future<void> main(List<String> args) async {
  final code = await runHarness(['daemon', 'serve', ...args]);
  await stdout.flush();
  await stderr.flush();
  exit(code);
}
