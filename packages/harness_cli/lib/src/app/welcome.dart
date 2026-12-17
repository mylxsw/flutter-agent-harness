import 'controller.dart';
import 'conversation.dart';
import 'sessions.dart';
import 'workspace_info.dart';

/// The startup card. It is drawn once and scrolls away with the conversation.
class WelcomeBlock extends Block {
  final String workspace, model, permissionMode;
  final String? member;
  final GitStatus? git;
  final ProjectNotes? notes;
  final bool missingKey;
  final int resumedTurns;
  final bool resumed, demo, expert, authorizationChanged;
  final List<SessionSummary> recent;
  final AgentController? controller;
  WelcomeBlock({
    required this.workspace,
    this.member,
    this.expert = false,
    this.authorizationChanged = false,
    this.controller,
    required this.model,
    required this.permissionMode,
    required this.git,
    required this.notes,
    required this.missingKey,
    required this.resumed,
    required this.resumedTurns,
    required this.demo,
    required this.recent,
  }) : super(BlockKind.welcome, '');

  @override
  String get text =>
      'harness $harnessVersion\n$workspace\n$model\n$permissionMode';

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
    final owner = agent.ownerStatus;
    return WelcomeBlock(
      controller: agent,
      member: owner.member,
      expert: owner.expert,
      authorizationChanged: owner.authorizationChanged,
      workspace: homePath(agent.workspace.path, agent.env),
      model: agent.demo && !owner.expert ? 'scripted' : owner.model,
      permissionMode: owner.mode,
      git: GitStatus.read(agent.workspace),
      notes: owner.member == null ? agent.notes : null,
      missingKey: owner.missingKey,
      resumed: session != null,
      resumedTurns: agent.logicalTurns,
      demo: !owner.expert && agent.demo,
      recent: recent,
    );
  }
}
