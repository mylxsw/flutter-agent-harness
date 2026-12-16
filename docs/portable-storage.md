# Portable storage

## Replace one module

Import `package:flutter_agent_harness/harness.dart`. Keep the default implementations
for the modules you already use. For example, to supply Skills, implement
`SkillSource.catalog` and `SkillSource.load`, pass the source to `LocalCapabilities`,
and register its tools in `PolicyOptions`. This works with the existing model,
rules and session store. The [runnable Skill example](../example/portable_skill.dart)
uses the built-in `MemoryLog` and an offline model.

To replace sessions alone, pass a `JournalStore` to `Sessions`. Use
`await sessions.create()` and `DurableSession.stored(sessions.session(id))`.
The [runnable session example](../example/portable.dart) calls a tool, closes
the session and opens the same ID again. Its maps live for one process.
Replace those maps with your own persistence layer for restart recovery.
You can keep file rules by passing `PolicyOptions(policyHome: home)`.

Run both examples from the repository root after `dart pub get`.

```sh
dart example/portable_skill.dart
dart example/portable.dart
```

| Module | CLI file implementation | Public replacement |
| --- | --- | --- |
| Sessions, events, checkpoints and branching | `SessionStore`, `DurableSession(directory)`, `FileSessionRepository` | `Sessions(store)` owns journal creation and branching. An existing repository can instead implement `SessionRepository` and `SessionJournal`. |
| Skill discovery and content | `LocalCapabilities` with file mappings or `SkillDirectory` | Supply `skillSource` or pass `skills` to `LocalCapabilities.load`. `ConditionalSkillSource` is optional for version-aware reads. |
| MCP and capability settings | CLI configuration files and workspace overrides | Use `LocalCapabilities.load` with a `ConfigurationSource` or pass a static map. HTTP works without a directory. Local processes require a command host. |
| Model settings, instructions and project memory | CLI provider configuration and project `MEMORY.md` | Use `ModelProfile.load` with a `ConfigurationSource` and optional `TextSource` callbacks. Pass credentials separately to `build`, or inject a `ModelClient` directly. |
| Long-term memory | `MemoryStore(directory)` | Use `MemoryStore.stored(documents, namespace: tenant)`. Bind with `session` for file sessions or `bind` for `Sessions`. |
| Rules | `RuleStore` under `policyHome` | Supply `Rules(documents, workspaceId)` as `PolicyOptions.storedRules`. |
| Tasks | `HarnessEngine(taskDirectory: directory)` | Use `HarnessEngine.stored` with a journal and namespace. |
| External watches and schedules | Directory constructors of `TaskWatcher` and `ScheduleManager` | Open either independently with `TaskWatcher.open` or `ScheduleManager.open`. |
| Graphs, worker events and artifacts | `GraphStore(directory, policy, workers)` | Use `GraphStore.stored` with a journal and supply snapshot bytes to `runPlan`. |

## Commit and recovery contracts

A journal adapter implements `read` and `acquire`. Return a consistent detached
snapshot of rows and blobs. Return an empty snapshot for a missing key. Give
one writer a lease, reject competing writers with `SessionBusy`, and reject
stale leases on every append. Commit each batch atomically before completing
its future. `expectedLength` counts all rows in the journal. Each graph worker
has its own sequence. Accept blob-only batches with zero rows. Release the
lease on close. Keep model continuations private.

Await `submit`, `queueAsync`, `steerAsync` and `cancelAsync` for durable receipts.
While a workspace grant is committing, live input that introduces a new
protected value receives `SessionBusy`. Retry after the decision. Input
accepted earlier is checked before the rule write. Streaming text is provisional. A tool may already have run if its result
commit fails. Reopen and inspect unresolved effects before attempting any
retry. Reuse the original request ID with the same input. A custom policy
must tolerate repeated `beforeExecution` checks, including after a commit wait.

Use a `DocumentStore` for rules or memory alone. In `transact`, acquire the
key before calling the synchronous change function once with a detached
snapshot. Null replacement leaves it unchanged. Roll back on failure and
release ownership after commit. File memory with stored rules completes
the file update inside that callback. Stored memory with file rules holds a
rule read lock through commit.

Only when **both** memory and rules use document adapters does the memory
adapter need to coordinate two keys. Implement `GuardedDocumentStore` for
a shared adapter or `CoordinatedDocumentStore` for separate adapters. Keep the
rule snapshot stable through the memory commit. If a source cannot guarantee
that, reject the transaction. The session example shows both patterns in
one isolate.

Memory stays keyed by the original logical workspace or session ID. The
policy scope comes from `Transcript.policyWorkspace()`. The canonical coding
directory controls file access and must be separate from private memory.
Rebind a previously unbound memory handle after the first directory binding.
For a known intermediate build that keyed memory by the physical path,
use `bind(..., useLegacyFileRoot: true)` to reach its original receipts.
Directory identity follows the canonical path, including after asynchronous
waits. Replacing a directory at the same canonical path preserves its identity.

Subscribe to watcher events before starting the watcher. Commit the task
update with `applyExternalWakeAsync` before `acknowledgeAsync`. For scheduled
sessions, pass the schedule ID and occurrence to `Sessions.create` in its
`schedule` argument. Supply `recoverSession` to look up this pair on restart.
A claimed occurrence is never started twice. Close the engine before its
watcher and await the schedule manager's close.

## Recovering workspace approvals

Use the original policy when calling `session.recover(policy: options)`.
A different database or policy directory cannot confirm an outstanding
workspace approval. Recovery verifies the stored request and its rule receipt.
It never repeats a grant or runs the approved tool. A crash between individual
file writes can be repaired by calling recovery again.

The stable file format at `86f1dce3` did not create `workspaceGrantRequested`
events. Its ordinary rule files need no migration. Duplicate request receipts
go in a separate file so a stable reader can still read the rule journal.

Only intermediate development builds wrote requests without a rule source
and fingerprint. Automatic recovery stops with
`GrantRecoveryRequired.unboundOperation`. The original store cannot be
identified from that event alone. Stop other writers and have the operator
verify the original workspace and policy store from the deployment records.
Find the receipt with that request ID in `Rules.history()` or
`RuleStore.history(receipts: true)`. Inspect the original rule if it is a
duplicate. Revoking a shared rule affects every session that relies on it.

After human review, revoke the identified rule in that store and pass its ID
to `session.rejectLegacyGrant(operationId, policy: options, reviewedRuleId: id)`.
Pass null only if the operator confirmed no receipt exists in the original
store. If the store cannot be identified, leave the session blocked. This
operation records a denial only. Call `recover` again and start a new turn
for any action still needed.

## Capability authorization

Return a fresh, consistent JSON object on each configuration read. With
asynchronous settings and rules, the authorization point is the rule snapshot
between two matching configuration reads. Different snapshots reject the
operation. Include a monotonic revision in the JSON to detect a change followed
by a rollback. If both tables share a database, advance that revision in the
same transaction as any rule, mapping or trust change. Without a joint revision,
changes after the rule snapshot apply at the next authorization check. Independent
stores cannot guarantee atomicity with an external service.

Skill headers are filtered again after asynchronous reads. The approved
resource binds the path or source version, content digest and trust state.
Use the asynchronous `catalog` method for dynamically loaded settings.
MCP calls require the same live transport and catalog version through dispatch.
A list change requires fresh discovery.

## Dynamic tasks

Use `await HarnessEngine.stored(store, namespace: tenant)` for an independent
task ledger. The session repository can still use files or another adapter.
Pass the engine to the session and supply `taskEnvironment` for turns that
admit tasks. Omit the workspace for model-only children. A worktree requires
an explicit worktree manager and a real coding workspace. Local directories,
including relative paths, are identified by their canonical paths. If a workspace
or worktree store alias changes during a task, restore the original mapping
before retrying review or cleanup. Remote workspace names are kept as supplied.

Pass `TaskRole` registrations in `TaskEnvironment(roles: ...)` for named
subagents. The environment exposes a map keyed by `subagent:<name>` and
advertises those targets in the dispatch tool. The factory receives the
registered model ID, role instructions and optional `ThinkingLevel`. Supply
a fresh client and use the same output limit as the registration's
`outputReserve`. Pass model prices as `currency`, `inputPerMillion` and
`outputPerMillion` to account for reservations in the shared tree. A
monetary cap requires compatible prices for the selected role.

Provide a stable, non-secret `modelRevision` when a model ID can keep its
name across changes to its connection or effective settings. The ledger
stores a digest of the execution registration. Reattaching a live or
restored task requires a matching registration. Completed idempotent
dispatches return the stored receipt even if the role is later removed.
Custom roles inherit the parent's workspace and approval restrictions,
with read-only local file tools. Pass `TaskRole(tools: ...)` to limit a role
to exact, case-sensitive names from its parent's effective tools and the
local executor's tool set. Omit `tools` to inherit that set, or pass an empty
iterable to expose no tools. The same filtered set is used for tool schemas,
execution and descendant dispatch. The built-in coder and reviewer routes
continue to use the environment's default model factory.

Use `dispatchAsync`, `applyExternalWakeAsync` and `mergeAsync` with stored
tasks. Await `wait`, then read `statusFor`. Close the engine to release its
exclusive namespace lease. A second owner must receive `SessionBusy`.
Child audit events and tree reservations share the ledger. Treat its blobs as
private data. Provide the same redactor on every open. Opaque provider data
uses the same redaction, length and digest checks as session continuations.

A paused dispatch is tied to the child accepted after the tool hook ran.
Resuming checks its owner, task ID, key and request digest before consuming
the checkpoint. Removing the hook keeps the accepted request. A hook that
changes it on resume receives a denial. If an older journal lacks enough
evidence to identify the task, reopen the original ledger and check the
task before cancelling the wait. Retrying cannot start a replacement.

Pending named-role dispatches carry the host's role digest by call ID.
The digest binds the effective tool set independently of its order.
A mismatch returns `taskRoleChanged` before replay and keeps the pause
available for a retry with the original configuration. Resume checks the
waiting task tree before recording budget or deadline extensions. If the
host stopped while asking for approval, the approval record supplies the
role digest when the checkpoint is rebuilt, and the resumed call asks again.
Older checkpoints can replay built-in targets and match already admitted
tasks to their receipts. A pending named-role dispatch without a binding returns
`taskRoleBindingMissing`. Cancel that pause before issuing a new dispatch.

For `task_wait`, the first pause fixes the ordered task IDs and the wait
mode. Omitting the mode means `all`. A hook that changes the selection
or mode on resume gets `taskResumeMismatch` and no task results. An older
inconsistent checkpoint can resume only if the same invocation has an
earlier matching wait with the same wake cursors.

A branch inherits parent reservations through the selected message and
the costs of child trees already admitted at that point. Keep the original
task ledger available. Older tree journals lack per-reservation ownership.
Reusing a task from another turn leaves its charges with that original
turn. Before the first local child, only the copied parent reservations
count. Once a local child is included or its origin cannot be established,
ambiguous historical charges still count against the cap.

To reattach a stored read-only child paused on its descendants, dispatch the
original request with the original idempotency key, owner, run, workspace
and compatible permissions after opening the engine. The host resupplies
the prompt. Committed descendants return their recorded results. The engine
never launches an arbitrary in-flight effect on open. Interrupted work outside
a recoverable wait is marked failed or cancelled. External tasks reconcile
through their watch receipts. File tasks keep the existing interruption
behavior and retain child continuations in memory for the active lifetime.

## Workspace identity and concurrent effects

Keep logical workspace IDs stable. A session with an explicit workspace uses
it for sibling claims. With no ID, the canonical coding directory supplied by
the host becomes the shared scope. Give all sessions using the same mutable
resource the same scope. A file root is pinned by the first admitted
`runStarted` or `runResumed` record. Existing absolute paths and older
`workspaceBound` records remain authoritative. A direct `HarnessPolicy`
must match both the scope and the actual directory.

For intermediate builds that used file tools without recording the directory,
verify the original path using independent deployment records. Reopen with
`suppliedWorkspace`, call `confirmLegacyWorkspace(sessionId: id, requestId: key)`
and then reconcile outstanding writes. The confirmation is an operator
attestation. Leave the session blocked when the original path is uncertain.

File sessions in the standard store layout infer sibling scope even when
opened by directory. A custom shared journal can implement
`WorkspaceEffectIndex` for preflight and `WorkspaceEffectLease.appendClaimed`
for writes. Use `Transcript.effectWorkspace` to resolve existing sessions.
Check unresolved siblings and commit the start row in one transaction.
Keep a claim until resolution commits, even when the caller loses its lease.
An index without atomic claims rejects writes. With neither interface, the
host is responsible for serializing shared external resources.
