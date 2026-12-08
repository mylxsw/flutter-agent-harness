import 'runtime.dart' show Json;
import 'tasks.dart' show TaskState;

export 'tasks.dart' show TaskState;

enum ExternalAgentMode { push, poll, hybrid }

final class ExternalAgentCapabilities {
  const ExternalAgentCapabilities(
    this.mode, {
    this.messages = false,
    this.approvals = false,
    this.reconnect = false,
  });

  final ExternalAgentMode mode;
  final bool messages, approvals, reconnect;
}

/// The key is stable across retries and scoped to one watcher store.
final class ExternalDispatch {
  const ExternalDispatch({
    required this.key,
    required this.prompt,
    required this.workspace,
  });

  final String key, prompt, workspace;
}

final class ExternalReceipt {
  const ExternalReceipt(this.id);
  final String id;
}

final class ExternalObservation {
  const ExternalObservation(
    this.state, {
    this.progress,
    this.milestone,
    this.intervention,
    this.data = const {},
  });

  final TaskState state;

  /// A stable revision that changes only on meaningful progress.
  final String? progress;

  /// A unique milestone ID when the parent explicitly needs to wake.
  final String? milestone;

  /// Changes when a new intervention arrives in the same waiting state.
  final String? intervention;
  final Json data;

  Json toJson() => {
    'state': state.wire,
    if (progress != null) 'progress': progress,
    if (milestone != null) 'milestone': milestone,
    if (intervention != null) 'intervention': intervention,
    if (data.isNotEmpty) 'data': data,
  };

  factory ExternalObservation.fromJson(Json value) {
    final state = TaskState.values
        .where((state) => state.wire == value['state'])
        .firstOrNull;
    final progress = value['progress'];
    final milestone = value['milestone'];
    final intervention = value['intervention'];
    final data = value['data'];
    if (state == null ||
        (progress != null && progress is! String) ||
        (milestone != null && milestone is! String) ||
        (intervention != null && intervention is! String) ||
        (data != null && data is! Json)) {
      throw const FormatException('Invalid external task observation');
    }
    return ExternalObservation(
      state,
      progress: progress as String?,
      milestone: milestone as String?,
      intervention: intervention as String?,
      data: (data as Json?) ?? const {},
    );
  }
}

/// An adapter can prove that it stopped before reserving or launching the key.
final class ExternalDispatchContended implements Exception {
  const ExternalDispatchContended();
}

/// Adapters are configured by the host. Poll and receipt lookup are reads
/// against an existing job. They must never submit a prompt or call a model.
abstract class ExternalAgentAdapter {
  ExternalAgentCapabilities get capabilities;

  /// Repeating the key must return the same job or reject conflicting input.
  Future<ExternalReceipt> dispatch(ExternalDispatch request);

  /// Null means no receipt is known. A receipt lookup never replays input.
  Future<ExternalReceipt?> recover(String key);

  Future<ExternalObservation> poll(ExternalReceipt receipt);

  /// Also works before a receipt is available. Repeating cancellation is safe;
  /// a racing dispatch with this key must observe the cancellation.
  Future<void> cancel(String key, ExternalReceipt? receipt);

  Future<void> sendMessage(ExternalReceipt receipt, String message) =>
      Future.error(UnsupportedError('Agent does not accept messages'));

  Future<void> answerApproval(
    ExternalReceipt receipt,
    String requestId,
    String? optionId,
  ) => Future.error(UnsupportedError('Agent does not forward approvals'));

  /// Emits when an observation may have changed. The host reads the latest
  /// state via poll so push and polling share the same reconciliation path.
  Stream<void>? changes(ExternalReceipt receipt) => null;
}
