import 'dart:async';
import 'dart:io';

import 'package:flutter_agent_harness/graph.dart';
import 'package:flutter_agent_harness/graph_io.dart';
import 'package:harness_cli/src/app/args.dart';
import 'package:harness_cli/src/app/graph_command.dart';
import 'package:harness_cli/src/app/host.dart';
import 'package:path/path.dart' as p;

class ChildEffects implements GraphEffects {
  final Directory directory;
  ChildEffects(this.directory);

  @override
  Future<String?> recover(GraphEffectRequest request) =>
      OfflineGraphEffects(directory).recover(request);

  @override
  Future<String> dispatch(GraphEffectRequest request) async {
    final response = await Process.run(Platform.resolvedExecutable, [
      'effect',
      directory.path,
      request.key,
      request.kind.name,
      request.payload,
    ]);
    if (response.exitCode != 0)
      throw const FileSystemException('Effect child failed');
    return (response.stdout as String).trim();
  }
}

Future<void> main(List<String> args) async {
  if (args.first == 'effect') {
    final directory = Directory(args[1])..createSync(recursive: true);
    File(
      p.join(directory.path, 'invocations'),
    ).writeAsStringSync('${args[2]}\n', mode: FileMode.append, flush: true);
    final request = GraphEffectRequest(
      args[2],
      args[4],
      GraphEffectKind.values.byName(args[3]),
    );
    stdout.writeln(await OfflineGraphEffects(directory).dispatch(request));
    return;
  }

  final pointToStop = args[0];
  final (:flags, :positional) = parseArgs(args.sublist(1));
  final effects = ChildEffects(
    Directory(p.join(flags['--store']!, 'graph-effects')),
  );
  exitCode = await runGraphCommand(
    HarnessHost.io(),
    flags,
    positional,
    effects: effects,
    checkpoint: (point, task) async {
      if (pointToStop == 'holdPublication' && point == 'beforePublication') {
        final store = flags['--store']!;
        File(p.join(store, 'publication-ready')).createSync();
        final release = File(p.join(store, 'publication-release'));
        for (var tries = 0; !release.existsSync() && tries < 400; tries++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        if (!release.existsSync())
          throw StateError('Publication test timed out');
      }
      if (pointToStop != point || task != null && task != 'publish-a') return;
      Process.killPid(pid, ProcessSignal.sigkill);
      await Completer<void>().future;
    },
  );
}
