import 'dart:io';

import 'package:harness_cli/harness_cli.dart';
import 'package:harness_cli/src/daemon/transport.dart';

Future<void> main(List<String> args) async {
  if (args.firstOrNull == 'wait-for-daemon') {
    try {
      final connection = await DaemonEndpoint(args[1]).ensureRunning(
        start: true,
        startupTimeout: Duration(milliseconds: int.parse(args[2])),
      );
      connection.close();
    } on DaemonStartupError catch (error) {
      stderr.writeln(error.message);
      exitCode = 1;
    }
    return;
  }

  if (args.take(2).join(' ') == 'daemon serve') {
    final store = args[args.indexOf('--store') + 1];
    File(
      '$store/fixture-launches',
    ).writeAsStringSync('$pid\n', mode: FileMode.append);
    if (Platform.environment['HARNESS_FIXTURE_DAEMON_MODE'] == 'exit') {
      stderr.writeln('Fixture launch failure');
      exitCode = 7;
      return;
    }
    final delay = int.parse(
      Platform.environment['HARNESS_FIXTURE_DAEMON_DELAY'] ?? '1200',
    );
    await Future<void>.delayed(Duration(milliseconds: delay));
  }

  final code = await runHarness(args);
  await stdout.flush();
  await stderr.flush();
  exit(code);
}
