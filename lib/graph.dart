/// Static task graphs and their host-side authority and publication rules.
library;

import 'dart:collection';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'runtime.dart';
import 'strategy.dart';

typedef GraphRef = ({String task, String port});

String graphDigest(List<int> bytes) => sha256.convert(bytes).toString();
String graphJson(Object? value) => jsonEncode(_ordered(value));

Object? _ordered(Object? value) => switch (value) {
  Map<String, dynamic> map => SplayTreeMap<String, Object?>.from(
    map.map((key, item) => MapEntry(key, _ordered(item))),
  ),
  List items => items.map(_ordered).toList(),
  _ => value,
};

String graphId(Object? value) {
  if (value is! String ||
      !RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$').hasMatch(value)) {
    throw const FormatException('Expected a lowercase graph identifier');
  }
  return value;
}

/// Portable, unambiguous names for snapshot sources and versioned outputs.
String graphPath(Object? value) {
  if (value is! String || value.length > 240) {
    throw const FormatException('Invalid graph path');
  }
  for (final component in value.split('/')) {
    if (!RegExp(r'^[a-zA-Z0-9_-][a-zA-Z0-9_.-]*$').hasMatch(component) ||
        component.endsWith('.') ||
        RegExp(
          r'^(con|prn|aux|nul|com[0-9]|lpt[0-9])$',
          caseSensitive: false,
        ).hasMatch(component.split('.').first)) {
      throw FormatException('Invalid graph path: $value');
    }
  }
  return value;
}

void graphFields(Json row, Set<String> allowed) {
  if (row.keys.any((key) => !allowed.contains(key))) {
    throw const FormatException('Unknown graph field');
  }
}

/// Host-owned ports. Readers are role names, with "aggregate" reserved for
/// publication to the CLI operator.
class GraphPort {
  final String type;
  final Set<String> readers;
  GraphPort(this.type, Set<String> readers)
    : readers = Set.unmodifiable(readers);

  Json get description => {'type': type, 'readers': readers.toList()..sort()};
}

enum GraphEffectKind { keyed, unqueryable }

class GraphRole {
  final String revision;
  final Map<String, String> inputs;
  final Map<String, GraphPort> outputs;
  final int units;
  final bool readsSnapshot;
  final Map<String, String> writes;
  final GraphEffectKind? effect;

  GraphRole({
    required this.revision,
    required Map<String, String> inputs,
    required Map<String, GraphPort> outputs,
    required this.units,
    this.readsSnapshot = false,
    Map<String, String> writes = const {},
    this.effect,
  }) : inputs = Map.unmodifiable(inputs),
       outputs = Map.unmodifiable(outputs),
       writes = Map.unmodifiable(writes);

  Json get description => {
    'revision': revision,
    'inputs': inputs,
    'outputs': outputs.map((key, port) => MapEntry(key, port.description)),
    'units': units,
    'readsSnapshot': readsSnapshot,
    'writes': writes,
    'effect': effect?.name,
  };
}

class GraphPolicy {
  final Map<String, GraphRole> roles;
  final int maxBudget, maxParallel;
  GraphPolicy(
    Map<String, GraphRole> roles, {
    required this.maxBudget,
    required this.maxParallel,
  }) : roles = Map.unmodifiable(roles);
}

GraphRef _reference(String text) {
  final parts = text.split('.');
  if (parts.length != 2) throw FormatException('Invalid port reference: $text');
  return (task: graphId(parts[0]), port: graphId(parts[1]));
}

class GraphTask {
  final String id, roleName;
  final GraphRole role;
  final Map<String, GraphRef> bindings;
  final List<String> snapshot;
  final Map<String, String> writes;

  final StrategyStep? strategy;

  int get units => role.units * (strategy?.maxRequests ?? 1);

  GraphTask._(
    this.id,
    this.roleName,
    this.role,
    Map<String, GraphRef> bindings,
    List<String> snapshot,
    Map<String, String> writes,
    this.strategy,
  ) : bindings = Map.unmodifiable(bindings),
      snapshot = List.unmodifiable(snapshot),
      writes = Map.unmodifiable(writes);

  Set<String> get dependencies =>
      bindings.values.map((ref) => ref.task).toSet();
}

class GraphPlan {
  final String manifest, authority;
  final int budget, parallel;
  final AgentStrategy? strategy;
  final Duration? timeLimit;
  final Map<String, String> sources;
  final Map<String, GraphTask> tasks;
  final List<GraphRef> aggregate;

  GraphPlan._(
    this.manifest,
    this.authority,
    this.budget,
    this.parallel,
    this.strategy,
    this.timeLimit,
    Map<String, String> sources,
    Map<String, GraphTask> tasks,
    List<GraphRef> aggregate,
  ) : sources = Map.unmodifiable(sources),
      tasks = Map.unmodifiable(tasks),
      aggregate = List.unmodifiable(aggregate);

  String get digest => graphDigest(utf8.encode(manifest));

  factory GraphPlan.validate(Json json, GraphPolicy policy) {
    try {
      return _validate(json, policy);
    } on TypeError {
      throw const FormatException('Invalid graph manifest field type');
    }
  }

  static GraphPlan _validate(Json json, GraphPolicy policy) {
    final coordinated = json['version'] == 2;
    graphFields(json, {
      if (coordinated) ...{'strategy', 'deadlineMs'},
      'version',
      'budget',
      'parallel',
      'snapshot',
      'tasks',
      'aggregate',
    });
    final budget = json['budget'], parallel = json['parallel'];
    if (json['version'] is! int ||
        (!coordinated && json['version'] != 1) ||
        budget is! int ||
        budget < 1 ||
        budget > policy.maxBudget ||
        parallel is! int ||
        parallel < 1 ||
        parallel > policy.maxParallel) {
      throw const FormatException(
        'Unsupported graph version, budget or parallelism',
      );
    }
    final strategy = coordinated
        ? StrategyStep.parseMode(json['strategy'])
        : null;
    final deadlineMs = coordinated ? json['deadlineMs'] as int : null;
    if (deadlineMs != null && (deadlineMs < 1 || deadlineMs > 86400000)) {
      throw const FormatException('Expected a deadline from 1 ms to 24 hours');
    }
    final sources = <String, String>{
      for (final entry in (json['snapshot'] as Json).entries)
        graphId(entry.key): graphPath(entry.value),
    };
    final rows = (json['tasks'] as List).cast<Json>();
    if (rows.isEmpty || rows.length > 128 || sources.length > 128) {
      throw const FormatException('Graph size outside supported bounds');
    }
    final tasks = <String, GraphTask>{};
    if (policy.roles.containsKey('aggregate')) {
      throw const FormatException('Aggregate is a reserved principal');
    }
    for (final row in rows) {
      graphFields(row, {
        'id',
        'role',
        'inputs',
        'snapshot',
        'writes',
        if (coordinated) 'strategy',
      });
      final id = graphId(row['id']), roleName = graphId(row['role']);
      final role = policy.roles[roleName];
      if (tasks.containsKey(id) ||
          role == null ||
          role.units < 1 ||
          role.units > budget) {
        throw FormatException('Invalid task id, role or budget: $id');
      }
      final bindings = <String, GraphRef>{
        for (final entry in (row['inputs'] as Json).entries)
          graphId(entry.key): _reference(entry.value as String),
      };
      final snapshot = (row['snapshot'] as List? ?? []).map(graphId).toList();
      final writes = <String, String>{
        for (final entry in (row['writes'] as Json? ?? {}).entries)
          graphPath(entry.key).toLowerCase(): graphId(entry.value),
      };
      if (bindings.length != role.inputs.length ||
          !bindings.keys.every(role.inputs.containsKey) ||
          snapshot.toSet().length != snapshot.length ||
          snapshot.isNotEmpty && !role.readsSnapshot ||
          !snapshot.every(sources.containsKey) ||
          writes.length != (row['writes'] as Json? ?? {}).length ||
          writes.entries.any(
            (e) =>
                role.writes[e.key] != e.value ||
                !role.outputs.containsKey(e.value),
          )) {
        throw FormatException('Unauthorized bindings for task $id');
      }
      final step = strategy == null
          ? null
          : StrategyStep.parse(row['strategy'] as Json? ?? {}, strategy);
      final task = GraphTask._(
        id,
        roleName,
        role,
        bindings,
        snapshot,
        writes,
        step,
      );
      if (task.units > budget ||
          step != null &&
              step.mode != AgentStrategy.workflow &&
              (role.effect != null || writes.isNotEmpty)) {
        throw FormatException('Invalid strategy budget or effect for $id');
      }
      tasks[id] = task;
    }
    if (strategy != null &&
        strategy != AgentStrategy.workflow &&
        !tasks.values.any((task) => task.strategy?.mode == strategy)) {
      throw const FormatException(
        'The selected strategy must execute at least one task',
      );
    }
    GraphPort port(GraphRef ref, String reader) {
      final port = tasks[ref.task]?.role.outputs[ref.port];
      if (port == null || !port.readers.contains(reader)) {
        throw FormatException(
          'Unauthorized artifact edge from ${ref.task}.${ref.port} to $reader',
        );
      }
      return port;
    }

    for (final task in tasks.values) {
      for (final binding in task.bindings.entries) {
        if (port(binding.value, task.roleName).type !=
            task.role.inputs[binding.key]) {
          throw FormatException(
            'Invalid artifact type for ${task.id}.${binding.key}',
          );
        }
      }
    }
    final pending = tasks.values.toList();
    final visited = <String>{};
    while (pending.isNotEmpty) {
      final ready = pending
          .where((task) => visited.containsAll(task.dependencies))
          .toList();
      if (ready.isEmpty)
        throw const FormatException('Task graph contains a cycle');
      visited.addAll(ready.map((task) => task.id));
      pending.removeWhere(ready.contains);
    }
    final aggregate = (json['aggregate'] as List)
        .cast<String>()
        .map(_reference)
        .toList();
    if (aggregate.isEmpty ||
        aggregate.length > 64 ||
        aggregate.toSet().length != aggregate.length) {
      throw const FormatException('Expected unique aggregate ports');
    }
    for (final ref in aggregate) {
      port(ref, 'aggregate');
    }
    return GraphPlan._(
      graphJson(json),
      graphDigest(
        utf8.encode(
          graphJson({
            'maxBudget': policy.maxBudget,
            'maxParallel': policy.maxParallel,
            'roles': {
              for (final task in tasks.values)
                task.roleName: task.role.description,
            },
          }),
        ),
      ),
      budget,
      parallel,
      strategy,
      deadlineMs == null ? null : Duration(milliseconds: deadlineMs),
      sources,
      tasks,
      aggregate,
    );
  }
}

/// Identity and authority travel together in coordinator-owned commit records.
class GraphArtifact {
  final String run, task, session, port, type, digest;
  final int length;

  GraphArtifact(
    this.run,
    this.task,
    this.session,
    this.port,
    this.type,
    this.digest,
    this.length,
  );

  factory GraphArtifact.read(Json json) => GraphArtifact(
    json['run'] as String,
    json['task'] as String,
    json['session'] as String,
    json['port'] as String,
    json['mediaType'] as String,
    json['digest'] as String,
    json['length'] as int,
  );

  Json get record => {
    'run': run,
    'task': task,
    'session': session,
    'port': port,
    'mediaType': type,
    'digest': digest,
    'length': length,
  };

  void verify(String run, GraphTask task, String session, String port) {
    if (this.run != run ||
        this.task != task.id ||
        this.session != session ||
        this.port != port ||
        type != task.role.outputs[port]?.type ||
        length < 0 ||
        length > graphOutputLimit ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(digest)) {
      throw const FormatException('Invalid graph artifact provenance');
    }
  }
}

const graphArtifactLimit = 1024 * 1024;
const graphOutputLimit = 64 * 1024;

class GraphAdmission {
  final String session;
  final int attempt;
  final Map<String, String?> bases;
  GraphAdmission(this.session, this.attempt, Map<String, String?> bases)
    : bases = Map.unmodifiable(bases);
}

/// Rebuild the scheduler from complete records. Journal publication is the
/// sole point at which a result, write or aggregate becomes visible.
class GraphState {
  final GraphPlan plan;
  final String run;
  final admissions = <String, GraphAdmission>{};
  final commits = <String, Map<String, GraphArtifact>>{};
  final conflicts = <String, Json>{};
  final versions = <String, String>{};
  final _sessionIds = <String>{};
  int allocated = 0;
  String? aggregate, stopReason;

  int get reserved => admissions.keys
      .where(
        (task) => !commits.containsKey(task) && !conflicts.containsKey(task),
      )
      .fold(0, (total, task) => total + plan.tasks[task]!.units);

  GraphState(this.plan, this.run);

  String? sessionFor(String task) => admissions[task]?.session;

  void apply(Json row) {
    switch (row['type']) {
      case 'admit':
        final task = plan.tasks[row['task']];
        final session = row['worker'] as String;
        final previous = admissions[row['task']];
        final bases = (row['bases'] as Json).cast<String, String?>();
        if (previous != null && row['attempt'] == previous.attempt) {
          if (previous.session == session &&
              graphJson(previous.bases) == graphJson(bases))
            return;
          throw const FormatException('Conflicting duplicate graph admission');
        }
        if (task == null ||
            commits.containsKey(task.id) ||
            conflicts.containsKey(task.id) ||
            !commits.keys.toSet().containsAll(task.dependencies) ||
            task.units > plan.budget - allocated ||
            row['attempt'] != (admissions[task.id]?.attempt ?? 0) + 1 ||
            session == run ||
            !RegExp(r'^[a-f0-9]{32}$').hasMatch(session) ||
            (admissions[task.id]?.session ?? session) != session ||
            (admissions[task.id] == null && !_sessionIds.add(session)) ||
            graphJson(bases) !=
                graphJson(
                  previous?.bases ??
                      {
                        for (final target in task.writes.keys)
                          target: versions[target],
                      },
                )) {
          throw const FormatException('Invalid graph admission');
        }
        admissions[task.id] = GraphAdmission(
          session,
          row['attempt'] as int,
          bases,
        );
        allocated += task.units;
      case 'commit':
      case 'conflict':
        final task = plan.tasks[row['task']];
        final admission = admissions[row['task']];
        if (task == null ||
            admission == null ||
            row['attempt'] != admission.attempt) {
          throw const FormatException('Unbound graph result');
        }
        final artifacts = (row['outputs'] as Json).map(
          (key, value) => MapEntry(key, GraphArtifact.read(value as Json)),
        );
        if (artifacts.length != task.role.outputs.length ||
            !task.role.outputs.keys.every(artifacts.containsKey)) {
          throw const FormatException('Incomplete graph result');
        }
        for (final entry in artifacts.entries) {
          entry.value.verify(run, task, admission.session, entry.key);
        }
        final old = commits[task.id];
        if (old != null || conflicts.containsKey(task.id)) {
          final previous = old == null
              ? conflicts[task.id]!['outputs']
              : {
                  for (final entry in old.entries)
                    entry.key: entry.value.record,
                };
          if ((old == null) != (row['type'] == 'conflict') ||
              graphJson(previous) != graphJson(row['outputs']) ||
              old == null &&
                  graphJson(conflicts[task.id]!['targets']) !=
                      graphJson(row['targets'])) {
            throw const FormatException('Conflicting duplicate graph result');
          }
          return;
        }
        final stale = {
          for (final target in task.writes.keys)
            if (versions[target] != admission.bases[target])
              target: {
                'expected': admission.bases[target],
                'current': versions[target],
                'proposed': artifacts[task.writes[target]!]!.digest,
              },
        };
        if (stale.isNotEmpty) {
          if (row['type'] != 'conflict' ||
              graphJson(row['targets']) != graphJson(stale)) {
            throw const FormatException(
              'Graph write conflict must be recorded',
            );
          }
          conflicts[task.id] = Map.unmodifiable(row);
          return;
        }
        if (row['type'] != 'commit')
          throw const FormatException('Invalid graph conflict');
        commits[task.id] = Map.unmodifiable(artifacts);
        for (final entry in task.writes.entries) {
          versions[entry.key] = artifacts[entry.value]!.digest;
        }
      case 'strategyPause':
        if (plan.strategy == null ||
            aggregate != null ||
            !const {'cancelled', 'deadline'}.contains(row['reason']) ||
            stopReason == 'deadline') {
          throw const FormatException('Invalid strategy pause');
        }
        stopReason = row['reason'] as String;
      case 'strategyResume':
        if (plan.strategy == null ||
            aggregate != null ||
            stopReason != 'cancelled') {
          throw const FormatException('Invalid strategy continuation');
        }
        stopReason = null;
      case 'publish':
        final digest = row['digest'];
        if (aggregate != null && digest == aggregate) return;
        if (commits.length != plan.tasks.length ||
            aggregate != null ||
            digest is! String ||
            !RegExp(r'^[a-f0-9]{64}$').hasMatch(digest)) {
          throw const FormatException('Invalid aggregate publication');
        }
        aggregate = digest;
      default:
        throw const FormatException('Unknown graph journal event');
    }
  }
}
