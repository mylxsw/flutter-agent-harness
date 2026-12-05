import 'dart:io';
import 'package:flutter_agent_harness/cli/harness_cli.dart';

Future<void> main(List<String> args) async {
  final code = await Harness(HarnessHost.io()).run(args);
  await stdout.flush();
  await stderr.flush();
  exit(code);
}
