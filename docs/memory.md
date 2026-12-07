# Scoped long-term memory

Memory is a local host capability. The CLI binds it to an existing session
and the session's canonical workspace. Start a normal session to obtain its
ID, then run the following commands from that workspace. Use the same
`--store` and `--config` options you use for the session when overriding their
defaults.

```sh
harness memory remember --session SESSION
harness memory recall --session SESSION
harness memory correct --session SESSION --id RECORD --revision 1
harness memory maintain --session SESSION
harness memory replay --session SESSION --id RECORD --revision 2
harness memory forget --session SESSION --id RECORD --revision 2
```

Remember, correct and derive read a line of text from standard input. Recall
reads a case-insensitive substring and returns up to 20 current matches.
Text and queries are limited to 16 KiB of UTF-8. A partition can hold up to
4 MiB, including retained receipts and reserved space for forgetting.
Mutations require a fresh approval even in permissive tiers. The CLI masks
interactive text input, discards interactive type-ahead before approval, prints
approvals to stderr and returns JSON on stdout.
An intentional recall or replay exposes the live text to the operator. Keep
credentials out of memory and keep recall output out of logs and shared evidence.
The CLI rejects recognizable credentials, configured connection secrets and
credentials from workspace MCP sources. Prompts and interactive echoes use
stderr so a successful command emits a single JSON document on stdout.

A successful mutation returns a record ID and revision. Supply the expected
revision for correction, derivation and forgetting. To retry a mutation after
an interruption, use a stable 32-character lowercase hexadecimal ID with
`--request` and repeat the original arguments. The current policy still applies.
An already committed operation returns its original receipt with
`"duplicate": true`, including after its record has been forgotten. A different
request with that operation ID fails. Replay takes a record ID and revision and
checks the current scope, policy and live revision each time.

## What persists

Each partition has a versioned snapshot containing live records, per-record
revisions and provenance, content-free tombstones and mutation receipts.
Provenance identifies the source session and opening event or the admitted
graph worker and attempt, plus the role, role revision, operation ID and
tool version. Imported records also carry the verified graph artifact identity
and digest. Correction keeps the original artifact provenance and records the
latest editor and operation. A derivation created with `memory derive --id RECORD --revision N`
has a parent record and revision. Correction replaces the text, and correction
or forgetting of a source invalidates its derivatives in the same transaction.

Snapshots for the CLI live under `memory-v1` in the configured session store.
The host checks that the memory root is outside the workspace and private to
the OS account. Each transaction locks one partition directory and loads the
current snapshot. A mutation flushes its replacement, publishes it by rename
and syncs the directory. Until rename the previous snapshot remains authoritative.
On the next access the host discards any interrupted staging file. The local
storage backend is enabled on macOS and Linux.

Mutation receipts contain no text. A keyed request digest detects mismatched
retries without keeping their arguments. Memory operations use host-only
native tools and keep their arguments and results out of session journals,
model requests, continuation state, history search, and graph worker journals.
Forgetting removes the live body and its derivatives from host-managed memory.
Exports, graph artifacts, terminal captures, OS backups and copies created
outside memory have separate lifetimes. The store trusts the local OS account
and its host processes. Keep it outside roots exposed to agent file tools.

## Graph scope and maintenance

`GraphStore` accepts optional `GraphMemory` configuration from the host. The
graph journal pins its workspace, storage location and writable roles. The
coordinator binds each worker's memory to the canonical workspace, graph
generation and logical task. Resuming an attempt keeps the same task partition.
Standalone session forks receive a fresh partition.

The coordinator owns the policy and approval channel. A worker receives only
the scoped operation interface. The coordinator supplies the worker's admitted
aliases after validating the
graph port, reader role, publication and blob digest. The worker can explicitly
import an admitted alias after approval. Import copies it into the recipient's
partition with artifact provenance. Record IDs, aliases and replay references
cannot select another task's memory partition. A graph worker's foreground
handle expires when its callback returns.

A host can give a maintenance job a partition handle with a single compact
operation. It opens only that partition, removes abandoned staging and checks
revision links under the same lock used by foreground transactions. The handle
supplies no content, cannot change live facts or publish artifacts, and requires
write authority at issuance. The host checks `memory_maintain` against current
workspace policy before opening the snapshot under the partition lock. A job
reopening after a restart must be issued a
handle from current host state.

### Graph CLI

On macOS or Linux, run the sample graph with its offline memory operations
enabled. Keep the store outside the workspace and pass the same options on
resume.

```sh
harness graph run --memory --workspace . --store STORE --id memory-review \
  --manifest example/graphs/review.json --pause-after-receipt publish-a
harness graph resume --memory --workspace . --store STORE --id memory-review
```

Approve each reviewer's private write and the synthesizer's import from its
admitted `left` port. Each reviewer recalls its own entry. The synthesizer
checks that it cannot recall either reviewer's private entry and rejects an
unbound alias. The consumer roles verify that their scoped handles deny
writes. The aggregate contains these check results and the published
artifacts. The private entries stay in their task partitions.
