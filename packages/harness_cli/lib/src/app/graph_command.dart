import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/graph.dart';
import 'package:flutter_agent_harness/graph_io.dart';
import 'package:flutter_agent_harness/runtime.dart' show newId;
import 'package:path/path.dart' as p;

import 'host.dart';

const _consumers = {
  'consumer',
  'keyed-consumer',
  'external-consumer',
  'writer',
};

GraphRole _consumer({
  GraphEffectKind? effect,
  Map<String, String> writes = const {},
}) => GraphRole(
  revision: 'offline-1',
  inputs: const {'summary': 'summary'},
  outputs: {
    'result': GraphPort('result', {'aggregate'}),
  },
  units: 1,
  writes: writes,
  effect: effect,
);

final _policy = GraphPolicy(
  {
    'reviewer': GraphRole(
      revision: 'offline-1',
      inputs: const {},
      outputs: {
        'review': GraphPort('review', {'synthesizer'}),
      },
      units: 1,
      readsSnapshot: true,
    ),
    'synthesizer': GraphRole(
      revision: 'offline-1',
      inputs: const {'left': 'review', 'right': 'review'},
      outputs: {'summary': GraphPort('summary', _consumers)},
      units: 1,
    ),
    'consumer': _consumer(),
    'keyed-consumer': _consumer(effect: GraphEffectKind.keyed),
    'external-consumer': _consumer(effect: GraphEffectKind.unqueryable),
    'writer': _consumer(
      writes: const {'report.txt': 'result', 'notes.txt': 'result'},
    ),
  },
  maxBudget: 512,
  maxParallel: 16,
);

Future<Map<String, String>> _work(GraphWork work) async {
  // Asynchronous deterministic workers let the CLI exercise dispatch and joins
  // without provider credentials. The worker never receives a filesystem path.
  await Future<void>.delayed(
    Duration(milliseconds: work.task.endsWith('-a') ? 35 : 5),
  );
  return switch (work.role) {
    'reviewer' => {
      'review': graphJson({
        'reviewer': work.task,
        'snapshot': work.snapshotDigest,
        'lines': work.snapshot.values.fold<int>(
          0,
          (count, text) => count + const LineSplitter().convert(text).length,
        ),
      }),
    },
    'synthesizer' => {'summary': graphJson(work.inputs)},
    _ => {
      'result': graphJson({
        'consumer': work.task,
        'summary': work.inputs['summary'],
        if (work.receipt != null) 'effect': work.receipt,
      }),
    },
  };
}

/// A local, fixed-cost effect recorder for the offline CLI roles. Files live
/// outside the per-task sessions and remain observable after coordinator exit.
class OfflineGraphEffects implements GraphEffects {
  final Directory directory;
  OfflineGraphEffects(this.directory);

  File _record(GraphEffectRequest request, {String? suffix}) {
    final key = graphDigest(utf8.encode(request.key));
    return File(p.join(directory.path, '$key${suffix ?? ''}.json'));
  }

  @override
  Future<String?> recover(GraphEffectRequest request) async =>
      request.kind == GraphEffectKind.keyed ? _recover(request) : null;

  String? _recover(GraphEffectRequest request) {
    final file = _record(request);
    if (!file.existsSync()) return null;
    final row = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    if (row['key'] != request.key ||
        row['payload'] != graphDigest(utf8.encode(request.payload))) {
      throw const FormatException('Effect key was reused with different input');
    }
    return row['receipt'] as String;
  }

  @override
  Future<String> dispatch(GraphEffectRequest request) async {
    directory.createSync(recursive: true);
    if (request.kind != GraphEffectKind.keyed) {
      return _publish(request, '-${newId()}');
    }
    final lock = File(
      '${_record(request).path}.lock',
    ).openSync(mode: FileMode.append);
    try {
      lock.lockSync(FileLock.blockingExclusive);
      return _recover(request) ?? _publish(request, '');
    } finally {
      lock.closeSync();
    }
  }

  String _publish(GraphEffectRequest request, String suffix) {
    final payload = graphDigest(utf8.encode(request.payload));
    final receipt = graphDigest(utf8.encode(graphJson([payload, suffix])));
    final temp = File(p.join(directory.path, '.${newId()}.tmp'));
    try {
      temp.writeAsStringSync(
        graphJson({'key': request.key, 'payload': payload, 'receipt': receipt}),
        flush: true,
      );
      temp.renameSync(_record(request, suffix: suffix).path);
    } finally {
      if (temp.existsSync()) temp.deleteSync();
    }
    return receipt;
  }
}

Future<int> runGraphCommand(
  HarnessHost host,
  Map<String, String> flags,
  List<String> positional, {
  GraphCheckpoint? checkpoint,
  GraphEffects? effects,
}) async {
  final command = positional.length == 2 ? positional[1] : '';
  final options = switch (command) {
    'run' => {'--manifest', '--pause-after-receipt'},
    'status' || 'resume' => <String>{},
    'resolve' => {
      '--task',
      '--key',
      '--dispatch',
      '--receipt',
      '--no-effect-evidence',
    },
    _ => throw const FormatException(
      'Expected graph run, status, resume or resolve',
    ),
  };
  graphFields(flags, {'--id', '--store', ...options});
  String require(String option) =>
      flags[option] ??
      (throw FormatException('Graph $command requires $option'));
  final id = graphId(require('--id'));
  String absolute(String value) =>
      p.normalize(p.isAbsolute(value) ? value : p.join(host.cwd.path, value));
  final root = Directory(absolute(require('--store')));
  final pause = flags['--pause-after-receipt'];
  if (pause != null) graphId(pause);
  final graph = GraphStore(
    Directory(p.join(root.path, 'graphs')),
    _policy,
    {for (final role in _policy.roles.keys) role: _work},
    effects:
        effects ??
        OfflineGraphEffects(Directory(p.join(root.path, 'graph-effects'))),
    checkpoint: (point, task) async {
      await checkpoint?.call(point, task);
      if (pause != null && point == 'afterReceipt' && task == pause) {
        throw const GraphPause();
      }
    },
  );
  final noEffect = flags['--no-effect-evidence'];
  final receipt = flags['--receipt'];
  final dispatch = int.tryParse(flags['--dispatch'] ?? '');
  if (command == 'resolve' &&
      ((noEffect == null) == (receipt == null) ||
          dispatch == null ||
          dispatch < 1)) {
    throw const FormatException(
      'Graph resolve requires --dispatch N and exactly one of --receipt or --no-effect-evidence',
    );
  }
  final result = switch (command) {
    'run' => await graph.run(id, File(absolute(require('--manifest')))),
    'resume' => await graph.resume(id),
    'resolve' => await graph.resolve(
      id,
      require('--task'),
      require('--key'),
      dispatch: dispatch!,
      outcome: (noEffect ?? receipt)!,
      noEffect: noEffect != null,
    ),
    _ => await graph.status(id),
  };
  host.terminal.write('${graphJson(result)}\n');
  return command == 'run' || command == 'resume'
      ? (result['state'] == 'completed' ? 0 : 1)
      : 0;
}
