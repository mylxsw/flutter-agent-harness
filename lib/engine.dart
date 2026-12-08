import 'approval_coordinator.dart';
import 'model.dart';
import 'runtime.dart';

export 'approval_coordinator.dart';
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
    this.externalApprovals = false,
    this.approvalTtl = const Duration(minutes: 15),
  }) : approvals = approvals ?? ApprovalCoordinator();

  final ApprovalCoordinator approvals;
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
