# Coordinate agents with task graphs

A version 2 graph selects a strategy with its `strategy` field. Supply a shared
`budget`, `parallel` limit and `deadlineMs`. The absolute deadline is recorded
when the run is created. The strategy engine reserves the worst-case number of
model requests for an admission, multiplied by the role's units. An interrupted
attempt remains charged. Model provider usage and graph units are separate.

- A **supervisor** selects an eligible member, sends a brief and accepts or
  returns the member's result. Only the accepted result is published.
- A **team** exposes an available item to its eligible members. A member can
  pass or claim it. The first claim commits a unique owner, and an independent
  reviewer sees the submitted version. The reviewer may approve or request one
  revision. A second return ends the item.
- A **workflow** admits tasks as their dependencies commit. A task can use
  any of these strategies. Downstream tasks receive the committed output of
  the selected strategy.
- A **swarm** starts with its designated entry member. Each member can finish
  or hand the work and a bounded message to an authorized peer. The plan
  declares directed edges and a handoff limit. Cycles and unreachable members
  are rejected.

All coordination calls handle text with no tools. Place external effects in
separate workflow steps and use the existing effect receipt protocol. A receipt
binds each committed coordination decision to its actor, phase and input.
Resuming replays those decisions, including claims, review and handoffs.
A model request interrupted before its decision commits can run again within
the shared budget. Workflow effects use their recorded dispatch key and
require reconciliation when the outcome remains unknown.

## Terminal

From a compiled harness, run a manifest with an isolated local store.

```sh
store=$(mktemp -d)
harness graph run --strategy workflow --id combined --store "$store" \
  --manifest example/strategies/combined.json --interactive
harness graph status --id combined --store "$store"
harness graph resume --id combined --store "$store" --interactive
```

Press Enter to start or resume. While work is active, Esc and Ctrl+C cancel it.
Use the arrow keys to scroll the outcomes, and Esc to return to the shell.
The screen shows the task strategy, last committed action, and run budget.
Pipe the graph command without `--interactive` to consume its JSON result.
The manifests named `supervisor`, `team`, `workflow` and `swarm` cover
each strategy. The combined manifest uses a team review upstream of a workflow
join and an effect. Version 1 manifests continue through the original graph
path. Ordinary harness sessions keep their existing turn limits.

The examples work offline with the registered roles `lead`, `alpha`, `beta`
and `review`. To use models, supply a `--config` with named `subagentRoles`
and reference those role names in the manifest. Use `--model` or `--profile`
for regular workflow steps. Use the same role and model configuration on
restart. Active coordination checks live role configuration while a request
runs and again before committing its decision.

## Dart SDK

Import `package:flutter_agent_harness/harness.dart`. Use `GraphStore.runPlan`
for a decoded version 2 plan, or `GraphStore.run` for a manifest file. Configure
`StrategyAuthority` with role revisions and a tool-free `StrategyWorker`.
The worker receives a typed request with its actor, phase, admitted inputs,
deadline and cancellation. A host that supports revocation supplies
`currentRevisions` and emits on `changes` when authority changes. The adapter
honors the supplied cancellation signal and returns only the decision.
The SDK checks the identity again before persisting that decision. The targeted
`test/strategy_test.dart` suite contains SDK examples for each policy, including
revision and cancellation recovery.
