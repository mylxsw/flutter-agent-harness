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
