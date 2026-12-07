import 'dart:async';

import 'runtime.dart' show Cancellation, Json;

enum HookAction { allow, deny, modify }

/// A hook may replace tool arguments. The runtime still authorizes and
/// validates the resulting call.
final class HookDecision {
  final HookAction action;
  final Json? arguments;
  final String? reason;

  const HookDecision.allow() : this._(HookAction.allow);
  const HookDecision.deny([String? reason])
    : this._(HookAction.deny, reason: reason);
  const HookDecision.modify(Json arguments)
    : this._(HookAction.modify, arguments: arguments);

  const HookDecision._(this.action, {this.arguments, this.reason});
}

typedef HookGuard = FutureOr<HookDecision> Function(Json, Cancellation);
typedef HookObserver = FutureOr<void> Function(Json, Cancellation);

/// Optional lifecycle callbacks for a session turn. Hosts can supply synchronous
/// or asynchronous callbacks without depending on the terminal or a process API.
final class SessionHooks {
  final HookGuard? beforeTurn, beforeToolCall;
  final HookObserver? afterToolCall, onTurnFinished, onTaskStateChanged;

  const SessionHooks({
    this.beforeTurn,
    this.beforeToolCall,
    this.afterToolCall,
    this.onTurnFinished,
    this.onTaskStateChanged,
  });
}
