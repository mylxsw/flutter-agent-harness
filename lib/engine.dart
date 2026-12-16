import 'dart:io';

import 'approval_coordinator.dart';
import 'model.dart';
import 'orchestrator.dart';
import 'runtime.dart';
import 'watcher.dart';
import 'storage.dart';

export 'approval_coordinator.dart';
export 'orchestrator.dart' hide WorkItemWriter;
export 'model.dart' show ModelClient, ImageContent;
export 'runtime.dart'
    show
        ApprovalDecision,
        Cancellation,
        EventLog,
        Json,
        MemoryLog,
        Model,
        RequestedTool,
        Reply,
        Run,
        Tool;

/// Runs the provider-neutral tool loop for embedded hosts, with no terminal or
/// transport dependencies. The host supplies tools, model and event storage.
final class HarnessEngine {
  HarnessEngine({
    ApprovalCoordinator? approvals,
    this.taskDirectory,
    this.externalWatches,
    this.externalApprovals = false,
    this.approvalTtl = const Duration(minutes: 15),
  }) : approvals = approvals ?? ApprovalCoordinator();

  static Future<HarnessEngine> stored(
    JournalStore store, {
    required String namespace,
    TaskWatcher? externalWatches,
    WorktreeManager? worktrees,
  }) async {
    final engine = HarnessEngine(externalWatches: externalWatches);
    engine._orchestrator = await Orchestrator.open(
      store,
      namespace: namespace,
      approvals: engine.approvals,
      externalWatches: externalWatches,
      worktrees: worktrees,
    );
    return engine;
  }

  final ApprovalCoordinator approvals;
  final Directory? taskDirectory;
  final TaskWatcher? externalWatches;
  Orchestrator? _orchestrator;
  bool _closed = false;

  Orchestrator? get orchestrator =>
      _closed || taskDirectory == null && _orchestrator == null
      ? null
      : _orchestrator ??= Orchestrator(
          taskDirectory!,
          approvals: approvals,
          externalWatches: externalWatches,
        );

  bool hasLiveTasks(String sessionId) =>
      _orchestrator?.hasLiveTasks(sessionId) ?? false;

  bool get hasRunningTasks => _orchestrator?.hasRunningTasks ?? false;

  void sweepTasks() => _orchestrator?.sweep();

  Future<void> close() async {
    _closed = true;
    await _orchestrator?.close();
  }

  final Duration approvalTtl;
  final bool externalApprovals;

  Future<String> execute(
    Run run,
    String message, {
    String? runId,
    List<ImageContent> images = const [],
  }) => run.execute(
    message,
    runId: runId,
    images: images,
    approvals: approvals,
    externalApprovals: externalApprovals,
    approvalTtl: approvalTtl,
  );
}
