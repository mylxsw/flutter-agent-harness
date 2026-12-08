import 'package:flutter_agent_harness/runtime.dart';

abstract interface class AgentView {
  void info(String title, Json fields);
  void notice(String message);
  void usageFooter(String message);
  void usageReport(String message);
  void finishStream();
  void turnEnded();
  void cancelled(int completedSteps);
  void delta(String text);
  void nonStreamedAnswer(String text);
  void event(Json event);
  Future<ApprovalDecision> approve(Json event);
  Future<Json?> ask(Json question);
}

abstract interface class RemotePromptView {
  bool get acceptsRemoteResponse;
  void dismissRemotePrompt();
}
