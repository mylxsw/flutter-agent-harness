import 'controller.dart';
import 'conversation.dart';
import 'sessions.dart';
import 'workspace_info.dart';

/// The startup card. It is drawn once and scrolls away with the conversation.
class WelcomeBlock extends Block {
  final String workspace, model, tier;
  final GitStatus? git;
  final ProjectNotes? notes;
  final String? missingKey, inferredFrom;
  final int resumedTurns;
  final bool resumed, demo;
  final List<SessionSummary> recent;
  WelcomeBlock({
    required this.workspace,
    required this.model,
    required this.tier,
    required this.git,
    required this.notes,
    required this.missingKey,
    required this.inferredFrom,
    required this.resumed,
    required this.resumedTurns,
    required this.demo,
    required this.recent,
  }) : super(BlockKind.welcome, '');

  @override
  String get text => 'harness $harnessVersion\n$workspace\n$model\n$tier';

  static WelcomeBlock of(AgentController agent) {
    final l = agent.l;
    final session = agent.session;
    final recent = <SessionSummary>[];
    if (session == null) {
      for (final d in agent.sessions.take(6)) {
        try {
          final s = SessionSummary.read(d, l);
          if (s.turns > 0) recent.add(s);
        } on Object {
          continue;
        }
        if (recent.length == 2) break;
      }
    }
    return WelcomeBlock(
      workspace: homePath(agent.workspace.path, agent.env),
      model: agent.demo ? 'scripted' : agent.modelName,
      tier: agent.tier,
      git: GitStatus.read(agent.workspace),
      notes: agent.notes,
      missingKey: agent.client == null ? agent.profile['apiKeyEnv'] : null,
      inferredFrom: agent.inferredFrom,
      resumed: session != null,
      resumedTurns: session?.transcript.starts.length ?? 0,
      demo: agent.demo,
      recent: recent,
    );
  }
}
