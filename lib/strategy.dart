/// Coordination policies for version 2 task graphs.
library;

import 'graph.dart';
import 'runtime.dart';

enum AgentStrategy { supervisor, team, workflow, swarm }

/// The operator's bounded coordination plan for one graph task.
final class StrategyStep {
  final AgentStrategy mode;
  final List<String> members;
  final String? controller, reviewer, entry;
  final Map<String, List<String>> handoffs;
  final int maxHandoffs;
  final String? brief;

  StrategyStep._(
    this.mode,
    this.members,
    this.controller,
    this.reviewer,
    this.entry,
    this.handoffs,
    this.maxHandoffs,
    this.brief,
  );

  Set<String> get actors => {...members, ?controller, ?reviewer};

  int get maxRequests => switch (mode) {
    AgentStrategy.workflow => 1,
    AgentStrategy.supervisor => 5,
    AgentStrategy.team => members.length + 4,
    AgentStrategy.swarm => maxHandoffs + 1,
  };

  static AgentStrategy parseMode(Object? value) =>
      AgentStrategy.values.where((mode) => mode.name == value).firstOrNull ??
      (throw const FormatException('Unknown agent strategy'));

  factory StrategyStep.parse(Json row, AgentStrategy graphMode) {
    final mode = parseMode(row['mode'] ?? graphMode.name);
    if (graphMode != AgentStrategy.workflow &&
        mode != AgentStrategy.workflow &&
        mode != graphMode) {
      throw const FormatException('Only a workflow can compose strategies');
    }
    graphFields(row, {
      'mode',
      if (mode != AgentStrategy.workflow) 'brief',
      if (mode != AgentStrategy.workflow) 'members',
      if (mode == AgentStrategy.supervisor) 'controller',
      if (mode == AgentStrategy.team) 'reviewer',
      if (mode == AgentStrategy.swarm) ...{'entry', 'handoffs', 'maxHandoffs'},
    });
    final brief = row['brief'] as String?;
    if (brief != null && (brief.trim().isEmpty || brief.length > 4096)) {
      throw const FormatException('Invalid coordination brief');
    }
    final members = List<String>.unmodifiable(
      (row['members'] as List? ?? []).map(graphId),
    );
    if ((mode != AgentStrategy.workflow && members.isEmpty) ||
        members.length > 8 ||
        members.toSet().length != members.length) {
      throw const FormatException('Expected one to eight unique members');
    }
    String independent(String field) {
      final actor = graphId(row[field]);
      if (members.contains(actor)) {
        throw const FormatException(
          'The controller or reviewer must be independent',
        );
      }
      return actor;
    }

    final controller = mode == AgentStrategy.supervisor
        ? independent('controller')
        : null;
    final reviewer = mode == AgentStrategy.team
        ? independent('reviewer')
        : null;
    final entry = mode == AgentStrategy.swarm ? graphId(row['entry']) : null;
    final maxHandoffs = mode == AgentStrategy.swarm
        ? row['maxHandoffs'] as int
        : 0;
    final handoffs = Map<String, List<String>>.unmodifiable({
      for (final edge in (row['handoffs'] as Json? ?? {}).entries)
        graphId(edge.key): List<String>.unmodifiable(
          (edge.value as List).map(graphId),
        ),
    });
    if (entry != null) {
      if (!members.contains(entry) ||
          maxHandoffs < 1 ||
          maxHandoffs > 7 ||
          handoffs.entries.any(
            (edge) =>
                !members.contains(edge.key) ||
                edge.value.toSet().length != edge.value.length ||
                !edge.value.every(members.contains),
          )) {
        throw const FormatException('Invalid swarm authority or handoff limit');
      }
      final active = <String>{}, seen = <String>{};
      void visit(String actor) {
        if (active.contains(actor)) {
          throw const FormatException('Swarm handoffs contain a cycle');
        }
        if (!seen.add(actor)) return;
        active.add(actor);
        for (final peer in handoffs[actor] ?? const <String>[]) {
          visit(peer);
        }
        active.remove(actor);
      }

      visit(entry);
      final reachable = <String>{entry};
      var frontier = <String>{entry};
      for (var hop = 0; hop < maxHandoffs && frontier.isNotEmpty; hop++) {
        frontier = {
          for (final actor in frontier)
            for (final peer in handoffs[actor] ?? const <String>[])
              if (reachable.add(peer)) peer,
        };
      }
      if (reachable.length != members.length) {
        throw const FormatException(
          'Every swarm member must be reachable within the handoff limit',
        );
      }
    }
    return StrategyStep._(
      mode,
      members,
      controller,
      reviewer,
      entry,
      handoffs,
      maxHandoffs,
      brief,
    );
  }
}

/// A tool-free text request. The role receives only the approved graph inputs
/// and the data admitted for this phase.
final class StrategyRequest {
  final String task, actor, phase;
  final AgentStrategy mode;
  final Json data;
  final Cancellation cancellation;
  final DateTime deadline;
  final void Function()? refreshAuthority;

  StrategyRequest({
    required this.task,
    required this.actor,
    required this.phase,
    required this.mode,
    required Json data,
    required this.cancellation,
    required this.deadline,
    this.refreshAuthority,
  }) : data = Map.unmodifiable(data);

  /// Check the wall clock after the host's synchronous authorization read.
  void checkActive({bool refresh = true}) {
    if (refresh) refreshAuthority?.call();
    if (!DateTime.now().isBefore(deadline)) throw ToolFailure('deadline');
    if (cancellation.cancelled) throw ToolFailure('cancelled');
  }
}

typedef StrategyWorker = Future<Json> Function(StrategyRequest request);

/// Host-owned model registrations. A revision identifies the effective
/// instructions and model configuration. A live loader can revoke a member
/// by omitting it or changing its revision.
final class StrategyAuthority {
  final Map<String, String> revisions;
  final StrategyWorker execute;
  final Map<String, String> Function()? currentRevisions;

  /// A broadcast stream that reports changes during active requests.
  final Stream<void>? changes;

  StrategyAuthority(
    Map<String, String> revisions,
    this.execute, {
    this.currentRevisions,
    this.changes,
  }) : revisions = Map.unmodifiable(revisions) {
    if (this.revisions.values.any((revision) => revision.isEmpty)) {
      throw ArgumentError('Expected a revision for each strategy member');
    }
    if (changes?.isBroadcast == false) {
      throw ArgumentError('Strategy changes must be a broadcast stream');
    }
  }

  bool permits(String actor) {
    final revision = revisions[actor];
    if (revision == null || revision.isEmpty) return false;
    try {
      return currentRevisions == null || currentRevisions!()[actor] == revision;
    } catch (_) {
      return false;
    }
  }
}
