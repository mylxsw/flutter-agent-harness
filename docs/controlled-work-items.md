# Coordinate controlled work items

A parent session can use its existing task tools to assign text work, request
independent review, request one revision if returned, and collect accepted
deliverables. Use locally registered named subagent roles and the
`inherit_readonly` workspace mode.

1. Call `task_dispatch` with the worker as `target`, the work in `prompt`,
   and `workItem: {"id":"facts","action":"claim","reviewer":"subagent:fact-checker"}`.
   Choose a reviewer role distinct from the worker. The claim pins both role
   registrations. Use an item ID of 1–64 letters, digits, underscores or hyphens,
   starting with a letter or digit.
2. Wait for the successful worker receipt. Call `task_dispatch` with the pinned
   reviewer as `target`, `"Review the work item."` as `prompt`, and the same
   work item ID. Set `action` to `review` and copy `taskId` and `sequence`
   from the worker receipt into `workItem`. The runner supplies the stored
   redacted title and deliverable. Define the acceptance criteria in the
   reviewer's role instructions. The reviewer has no tools or steering and
   returns a JSON verdict with `decision` (`approve` or `return`) and `reason`.
3. If returned, the parent can explicitly call `task_dispatch` with the
   original assignee, revision instructions in `prompt`, and `action` set
   to `rework`. Copy `taskId` and `sequence` from the return receipt into
   `workItem`. The runner supplies the prior deliverable and review reason.
   Review the revised receipt by repeating step 2. A second return ends the
   item with `workItemReworkExhausted`.
4. Call `task_list` with `{"workItems":true}` for the audit trail and the
   `accepted` collection. Use that collection as the input to final
   synthesis. It contains only approved current text, linked to its worker
   version and review receipt. The audit trail includes earlier receipts,
   reasons, and any pending action. The normal task status path can inspect
   individual receipts during work and review.

Include the usual `title` and `workspaceMode` on each dispatch. Use `wait: true`
or the ordinary `task_wait` tool. Controlled dispatch derives its key from
the item and slot. Retry the same request to retrieve its receipt. Competing
claims or conflicting requests cannot create another task for that slot.
The orchestrator owns work-item admission and state changes. When a work
item is restored, the ledger checks the reviewer's role and binding against
the original claim and the review's task ID and sequence against the delivery.
Resuming a work-item wait requires the task orchestrator and its tools.
The task ledger preserves each admission and its first terminal receipt
across restart. If the title matches credential patterns, the task ledger
stores a redacted title.
Controlled dispatch excludes caller-supplied keys, durable subagent sessions,
and custom output schemas. Budgets, deadlines, task cancellation and tool
policies still apply through the normal task runner. If a role binding changes,
the original configuration is required to replay the dispatch or advance the
item. An interrupted worker follows normal task recovery, which can mark its
receipt terminal without starting a replacement.

Dart hosts can use `TaskRequest`, `Orchestrator.dispatchAsync` and
`Orchestrator.workItems(scope)` from `package:flutter_agent_harness/harness.dart`.
Authenticated daemon clients can use `task.workItems` with the parent
`sessionId` to get the same audit and accepted-result view.

## Shared work for team members

Enable `team_work` in each participating `subagentRoles` tool allowlist.
Dart hosts also add `teamWorkToolName` to the root task environment tools.
Participating roles can use the team tool and the read-only file tools
explicitly granted to them. They cannot delegate tasks, steer other tasks, or
invoke filesystem writes, shell commands, external agents, or questions.
A single team belongs to one parent task session. Dispatch a named member in
`inherit_readonly` mode with a general instruction to check the shared queue.
The member chooses and claims its own item during its turn.

- The parent publishes an item using `action: "publish"`, an `id`, the work
  description in `text`, a list of eligible role targets in `workers`, and a
  different target in `reviewer`. Optional `dependencies` refer to existing
  items and must be approved before the item is available.
- Members use `discover`, then `claim` with the selected `id`. The claim
  returns a `version`. Use that version and the same ID to `submit` the text
  result. Only the live claim holder can submit that version.
- The designated reviewer uses `discover`, then `inspect` with the item ID.
  Use the returned evidence receipt and version with `approve` or `return`.
  Supply feedback in `text` for a return.
  The queue allows one revision. Another return exhausts the item. The parent
  uses `accepted` to collect current approved results.
- Use `send` with a `peer` role target, a stable request `key`, and `text`.
  The recipient uses `inbox` to receive messages and `ack` with the message
  ID after processing. Concurrent turns for the same role cannot both lease
  the same message. If the receiving turn ends before acknowledgement, the
  next eligible turn can receive the same message ID. Use this ID when
  deduplicating application processing. For text handling, use `process`
  with the message ID and output text before acknowledging. The task ledger
  records one processing receipt per message and returns it on replay.
  A recipient that sees a processing receipt can acknowledge directly.
  Retrying a send with the same key
  and content returns its original receipt, and acknowledged messages stay
  acknowledged across restart.

Publication, claims, submissions, verdicts and message transitions use the
same exclusive writer as task receipts. A new member can claim an abandoned
item only after the former holder has a committed terminal task receipt.
A committed text submission is itself the result receipt and remains
reviewable if the worker subsequently stops. The member tool surface permits
no external action execution, so reclaiming an unfinished item cannot repeat
an outside write. A failed or ambiguous storage commit fences the writer until
the ledger can be reopened. Hosted adapters must provide the exclusive,
fenced append contract of `JournalStore`. The engine rebuilds the queue
from validated transitions and admits each journal row as exactly one
record type. In file storage, team actions and their task lifecycle
receipts share `tasks/team.jsonl` so replay checks the actor at the
action's position. Hosted storage uses its existing journal order.
History without evidence of this ordering cannot authorize recovered
team actions. Non-team file journals remain separate.

Dart hosts can publish and collect with `Orchestrator.teamWork` and show the
queue with `Orchestrator.teamStatus` from
`package:flutter_agent_harness/harness.dart`. The normal task runner
supplies member identity to the model tool. Dart hosts install trusted
session authority with `Orchestrator.setTeamAuthority` before publishing
or launching a team member. Use its returned release callback when closing
the session. A released installation rejects new publication and admission.
Running team tasks retain their current authority and can still be revoked
until the last one reaches a terminal receipt. Install a fresh authority to
resume publication and admissions. Supply a live loader when the host can
read fresh role registrations on demand. Return the authorized roles,
including an empty list for complete revocation, or throw if the source
is unavailable. The host scheduler independently calls
`reconcileTeamAuthority` to stop revoked tasks; only a committed terminal
receipt releases their leases. Discover reads the committed queue and
does not reconcile other members. Team turns use a fixed prompt and do
not accept steering or previous subagent-session history. Reviewers use
`inspect` to retrieve a committed submission, then include its opaque
`receipt` with the version when approving or returning it. The receipt
belongs to that reviewer task and that exact submission.
The CLI checks the current configuration and provides
`/team` in both terminal modes. In the full-screen terminal, select a row and press
Enter to read its full result. Authenticated daemon clients can call
`task.team` with the parent `sessionId`.
