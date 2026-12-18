import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/graph.dart';
import 'package:flutter_agent_harness/graph_io.dart';
import 'package:flutter_agent_harness/orchestrator.dart';
import 'package:flutter_agent_harness/memory.dart';
import 'package:flutter_agent_harness/policy_host.dart';
import 'package:flutter_agent_harness/runtime.dart'
    show Cancellation, Json, ToolFailure, newId;
import 'package:flutter_agent_harness/strategy.dart';
import 'package:flutter_agent_harness/workspace.dart';
import 'package:path/path.dart' as p;

import '../tui/run_tui.dart' show runStrategyTui;
import 'strategy_model.dart';
import 'host.dart';
import 'catalog.dart';
import 'config.dart';
import 'controller.dart' show resolveModelSelection;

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

const _privateMarker = 'offline review memo';

Future<bool> _denied(Future<Object?> action, String reason) async {
  try {
    await action;
    return false;
  } on ToolFailure catch (error) {
    if (error.reason != reason) rethrow;
    return true;
  }
}

Future<Map<String, bool>> _memoryEvidence(
  GraphWork work,
  WorkerMemory memory,
) async {
  final remember = {'text': '$_privateMarker: ${work.task}'};
  switch (work.role) {
    case 'reviewer':
      final receipt = await memory.invoke(
        'memory_remember',
        remember,
        operation: digest({
          'session': work.session,
          'step': 'review',
        }).substring(0, 32),
      );
      final results =
          (await memory.invoke('memory_recall', {
                'query': _privateMarker,
              }))['matches']
              as List;
      return {
        'taskScope':
            results.length == 1 && results.single['id'] == receipt['id'],
      };
    case 'synthesizer':
      final private =
          (await memory.invoke('memory_recall', {
                'query': _privateMarker,
              }))['matches']
              as List;
      final unknown = await _denied(
        memory.invoke('memory_import', {'alias': 'unbound'}),
        'memoryArtifactNotAdmitted',
      );
      final receipt = await memory.invoke(
        'memory_import',
        {'alias': 'left'},
        operation: digest({
          'session': work.session,
          'step': 'import-left',
        }).substring(0, 32),
      );
      final result = (await memory.invoke('memory_replay', {
        'id': receipt['id'],
        'revision': receipt['revision'],
      }))['record'];
      return {
        'siblingScope': private.isEmpty,
        'unboundArtifactDenied': unknown,
        'admittedArtifact':
            result['text'] == work.inputs['left'] &&
            result['provenance']['artifact'] != null,
      };
    default:
      return {
        'readOnly': await _denied(
          memory.invoke('memory_remember', remember),
          'memoryDenied',
        ),
      };
  }
}

Future<Map<String, String>> _work(GraphWork work) async {
  // Asynchronous deterministic workers let the CLI exercise dispatch and joins
  // without provider credentials. The worker never receives a filesystem path.
  await Future<void>.delayed(
    Duration(milliseconds: work.task.endsWith('-a') ? 35 : 5),
  );
  final memory = work.memory;
  final evidence = memory == null ? null : await _memoryEvidence(work, memory);
  return switch (work.role) {
    'reviewer' => {
      'review': graphJson({
        'reviewer': work.task,
        if (evidence != null) 'memory': evidence,
        'snapshot': work.snapshotDigest,
        'lines': work.snapshot.values.fold<int>(
          0,
          (count, text) => count + const LineSplitter().convert(text).length,
        ),
      }),
    },
    'synthesizer' => {
      'summary': graphJson({
        ...work.inputs,
        if (evidence != null) 'memory': evidence,
      }),
    },
    _ => {
      'result': graphJson({
        'consumer': work.task,
        if (evidence != null) 'memory': evidence,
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
  final withMemory = flags.containsKey('--memory');
  final interactive = flags.containsKey('--interactive');
  final strategy = flags['--strategy'] == null
      ? null
      : StrategyStep.parseMode(flags['--strategy']);
  final terminal = host.terminal;
  if (interactive &&
      (terminal is! IoTerminal ||
          !terminal.inputIsTerminal ||
          !terminal.supportsAnsi ||
          withMemory ||
          command == 'resolve')) {
    throw const FormatException(
      'Interactive graphs need an ANSI terminal and run, status or resume without memory',
    );
  }
  if (flags.containsKey('--model') && flags.containsKey('--profile')) {
    throw const FormatException('Choose one graph model or profile');
  }
  final modelSpec = flags['--profile'] ?? flags['--model'];
  final settings = modelSpec == null ? null : Settings(host, flags);
  final catalog = settings == null ? null : Catalog(settings);
  final profile = modelSpec == null
      ? null
      : resolveModelSelection(settings!, catalog!, modelSpec);
  if (withMemory && !(Platform.isMacOS || Platform.isLinux)) {
    throw ToolFailure('memoryStorageUnavailable');
  }
  graphFields(flags, {
    '--id',
    '--store',
    '--strategy',
    '--interactive',
    ...options,
    '--model',
    '--profile',
    '--config',
    if (withMemory) ...{'--memory', '--workspace', '--permission-mode'},
  });
  String require(String option) =>
      flags[option] ??
      (throw FormatException('Graph $command requires $option'));
  final id = graphId(require('--id'));
  String absolute(String value) =>
      p.normalize(p.isAbsolute(value) ? value : p.join(host.cwd.path, value));
  final root = Directory(absolute(require('--store')));
  final pause = flags['--pause-after-receipt'];
  final workspace = withMemory
      ? Workspace(Directory(absolute(flags['--workspace'] ?? host.cwd.path)))
      : null;
  final memoryRoot = Directory(p.join(root.path, 'memory-v1'));
  if (workspace != null) {
    final target = MemoryStore(memoryRoot).location;
    final local = Platform.isMacOS
        ? workspace.root.toLowerCase()
        : workspace.root;
    final storage = Platform.isMacOS ? target.toLowerCase() : target;
    if (p.equals(local, storage) || p.isWithin(storage, local)) {
      throw ToolFailure('invalidMemoryLocation');
    }
  }
  final memoryPermissionMode = withMemory
      ? PolicyOptions(
          permissionMode: flags['--permission-mode'] ?? 'default',
        ).permissionMode
      : null;
  final input = workspace == null || command == 'status' || command == 'resolve'
      ? null
      : Input.of(host.terminal, echoToError: true);
  Future<void> approvalQueue = Future.value();
  final progress = interactive
      ? StreamController<Json>.broadcast(sync: true)
      : null;
  final strategySettings = flags['--config'] == null
      ? settings
      : settings ?? Settings(host, flags);
  final graph = Orchestrator.staticWorkflow(
    Directory(p.join(root.path, 'graphs')),
    _policy,
    {
      for (final role in _policy.roles.entries)
        role.key: profile == null
            ? _work
            : Orchestrator.modelGraphWorker(
                () => catalog!.build(profile),
                role.value.outputs.keys.toSet(),
                redact: settings!.redact,
              ),
    },
    strategyAuthority: graphStrategyAuthority(strategySettings),
    expectedStrategy: strategy,
    onProgress: progress?.add,
    workerBinding: profile == null
        ? null
        : digest({
            'worker': 'model-graph-1',
            'provider': profile['provider'],
            'model': profile['model'],
            'baseUrl': profile['baseUrl'],
          }),
    effects:
        effects ??
        OfflineGraphEffects(Directory(p.join(root.path, 'graph-effects'))),
    checkpoint: checkpoint,
    memory: workspace == null
        ? null
        : GraphMemory(
            MemoryStore(memoryRoot),
            Directory(workspace.root),
            {'reviewer', 'synthesizer'},
            policyFor: (role, session) => createPolicy(
              PolicyOptions(role: role, permissionMode: memoryPermissionMode!),
              workspace,
              root,
              session,
              const [],
              (_) {},
            ),
            approve: (task, approval) {
              final result = approvalQueue.then<bool>(
                (_) async =>
                    await input?.approveOnce(
                      host.terminal,
                      'Approve graph memory ${approval.metadata['name']} for $task once? [y/N]\n',
                    ) ??
                    false,
              );
              approvalQueue = result.then<void>(
                (_) {},
                onError: (Object _, StackTrace __) {},
              );
              return result;
            },
          ),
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
  Future<Json> execute(Cancellation signal, [bool resume = false]) async =>
      switch (resume ? 'resume' : command) {
        'run' => await graph.run(
          id,
          File(absolute(require('--manifest'))),
          pauseAfterReceipt: pause,
          cancellation: signal,
        ),
        'resume' => await graph.resume(id, cancellation: signal),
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
  Json? result;
  if (interactive) {
    try {
      final outcome = await runStrategyTui(
        terminal as IoTerminal,
        heading: strategy?.name ?? 'Task graph',
        action: command,
        progress: progress!.stream,
        execute: execute,
        color:
            !flags.containsKey('--no-color') &&
            !host.environment.containsKey('NO_COLOR'),
      );
      if (outcome.terminated) return 143;
      result = outcome.result;
    } finally {
      await progress!.close();
    }
    if (result == null) return 0;
  } else {
    final signal = Cancellation();
    final interrupts = terminal.interruptEvents.listen((_) => signal.cancel());
    try {
      result = input == null
          ? await execute(signal)
          : await input.session(() => execute(signal));
    } finally {
      await input?.subscription.cancel();
      await interrupts.cancel();
    }
  }
  terminal.write('${graphJson(result)}\n');
  final state = result!['state'];
  return state == 'error' ||
          (command == 'run' || command == 'resume') && state != 'completed'
      ? 1
      : 0;
}
