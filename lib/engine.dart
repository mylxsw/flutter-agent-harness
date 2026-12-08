import 'dart:io';

import 'approval_coordinator.dart';
import 'model.dart';
import 'orchestrator.dart';
import 'runtime.dart';

export 'approval_coordinator.dart';
export 'orchestrator.dart';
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
    this.externalApprovals = false,
    this.approvalTtl = const Duration(minutes: 15),
  }) : approvals = approvals ?? ApprovalCoordinator();

  final ApprovalCoordinator approvals;
  final Directory? taskDirectory;
  Orchestrator? _orchestrator;
  bool _closed = false;

  Orchestrator? get orchestrator => _closed || taskDirectory == null
      ? null
      : _orchestrator ??= Orchestrator(taskDirectory!, approvals: approvals);

  bool hasLiveTasks(String sessionId) =>
      _orchestrator?.hasLiveTasks(sessionId) ?? false;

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
