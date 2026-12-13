# Portable storage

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
an explicit worktree manager and a real coding workspace.

Use `dispatchAsync`, `applyExternalWakeAsync` and `mergeAsync` with stored
tasks. Await `wait`, then read `statusFor`. Close the engine to release its
exclusive namespace lease. A second owner must receive `SessionBusy`.
Child audit events and tree reservations share the ledger. Treat its blobs as
private data. Provide the same redactor on every open. Opaque provider data
uses the same redaction, length and digest checks as session continuations.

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
