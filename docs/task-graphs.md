# Run and recover local task graphs

For parent-directed claims, review, and revision during a session, see
[Controlled work items](controlled-work-items.md).

The CLI can run static graph roles as model-backed subagents. Pass `--model CONNECTION/MODEL` or `--profile ALIAS` with the same selection on `graph run`, `status`, `resume`, and `resolve`. Each model receives the admitted snapshot and bound inputs, then produces the role's declared output artifacts. The graph journal pins the model executor on admission and reuses completed worker receipts on replay.

Invocations without a model selection use the offline roles and local effect recorder. A
Dart host can supply its own trusted roles, workers, and effect adapter through
`lib/graph.dart` and `lib/graph_io.dart`. The graph code has no dependency
on the terminal UI.

From the repository root on macOS or supported Linux:

```sh
cd packages/harness_cli
dart pub get --enforce-lockfile
store=$(mktemp -d)
graph() { dart run bin/harness.dart graph "$@" --store "$store" --id review-1; }
graph run --manifest ../../example/graphs/review.json --pause-after-receipt publish-a
graph status
graph resume
graph resume
```

The first command exits 1 with `publish-a` interrupted after its receipt.
The pause target must exist and have an effect. Invalid targets are rejected
before a run is created. `publish-b` can finish independently. The two reviewers have distinct
session IDs and the same snapshot digest. The synthesis task receives only
their two approved reports. Both consumers receive only its summary. Resume
recovers `publish-a` and reports the aggregate in manifest order. The second
resume returns the same digest. An incomplete `run` or `resume` exits 1.
`status` exits 0 when the run can be inspected.

The complete records in `graphs/review-1/events.jsonl` show admissions, task
commits and aggregate publication. Each worker has its own journal under
`graphs/review-1/workers/`. The recorder stores the external effect under
`graph-effects/`. The example produces five task commits, one effect record
and one publication record. Five units cover those tasks, with one spare unit
for an interrupted worker attempt.

## Plan and authority

The operator approves the manifest by passing it to `graph run`. Version 1
declares a budget, maximum parallelism, snapshot file aliases, tasks and an
ordered list of aggregate ports. Input references take the form `task.port`
and establish dependencies. Each receiving role and its input type must match
the producer's port policy. The host validates the full graph before creating
a run journal or dispatching a worker. Resume uses the saved plan and checks
the current trusted policy against its recorded digest. A deployment that
changes worker semantics must update the role revision.

Snapshot aliases point to UTF-8 regular files relative to the manifest.
The coordinator opens the manifest and the snapshot files from the same
pinned directory. The kernel rejects symlink traversal. The coordinator
verifies the opened file and reads its bytes from that descriptor. It hashes
and stores those exact bytes, including a byte-order mark if present, before
sending a decoded immutable text view of each worker's bound values.

Snapshot capture requires macOS with `O_NOFOLLOW_ANY` support or Linux x64
or arm64 with `openat2` (Linux 5.6+) and `statx`. A platform without the
required capture primitives rejects new runs with snapshots before creating
the store. Windows supports runs whose manifests declare no snapshot sources. Workers have no CLI shell,
workspace path, session store or dynamic tool access through their task
context. Model output is accepted only on declared ports. A path or digest
embedded in a value remains text. The coordinator validates the run, producer,
session, port, type, length and content hash before using an artifact.

The CLI roles are `reviewer`, `synthesizer`, `consumer`,
`keyed-consumer`, `external-consumer` and `writer`. Only reviewers may receive
snapshot aliases. The writer may propose its `result` for `report.txt` or
`notes.txt`, with an explicit `writes` binding. Writes use the versioned
manifest inside the run. The coordinator publishes all targets for a task in
its single commit, checking each captured base digest. Disjoint changes
compose. An overlapping stale proposal remains visible as a conflict, with the
expected, current and proposed digests. To resolve a conflict, an operator
must authorize a new plan incorporating the desired result. A resume retains
the original bases.

## Recovery

A single coordinator holds an OS lock that excludes separate processes and
Dart isolates. It admits parallel tasks from the same
published state and reserves their fixed units against a single budget before
dispatch. Each new worker attempt has its own reservation. Completion or
conflict settles the reservation, and retrying an incomplete worker attempt
charges its previous bound. Uncertain reservations remain in the journal
across restart. The graph budget counts role admissions and effect-recorder units. Model-backed roles also incur the configured provider’s token charges.

| Last durable point | What resume does |
| --- | --- |
| Admission or effect intent, before dispatch marker | Reuses the reserved attempt and dispatches the effect. |
| Dispatch marker without receipt | Looks up the same key and payload. A keyed adapter may safely retry the key. An ambiguous unqueryable effect blocks its task. |
| Receipt, before worker completion | Reuses the receipt. An incomplete worker execution may consume a new bounded attempt. |
| Terminal worker answer, before the finish record | Verifies the answer, its request and approved inputs, then records completion for the same attempt. |
| Worker completion or blob staging | Recovers the completed worker output and commits it with verified artifact references. |
| Task commit | Reuses the declared result. Identical duplicate result records fold once. A conflicting result is rejected. |
| Aggregate staged or published | Recomputes the same ordered bytes before publication. After publication, returns the recorded digest. |

For an unqueryable effect, inspect the external system before recording a
resolution. Use the key and dispatch number shown by `status`:

```sh
graph resolve --task publish-a --key "$effect_key" --dispatch 1 --receipt "$receipt"
graph resume
```

Use `--no-effect-evidence "…"` in place of `--receipt` only after establishing
that the earlier dispatch finished without an effect or charge. The journal
ties this attestation to that dispatch, permitting a later dispatch. A CLI
operator's attestation is trusted evidence. An adapter-supplied receipt must
attest to the exact key and payload.

Exactly-once visibility applies to committed task results, run-owned writes
and the aggregate under the local coordinator lock. An external operation can
complete before its receipt is recorded. Automatic replay depends on the
adapter's guarantee for the same key and payload, including in-flight
duplicates. With an ambiguous unqueryable operation, only independent branches
can progress. The journal drops a partial final line under the writer lock and
rejects invalid complete records.

This is process-crash recovery on a local filesystem. The store, host policy,
workers and adapters run under the operator's trust. The worker context scopes
data passed to tasks. OS isolation for arbitrary Dart plug-ins, adversarial
edits to the store, and power-loss durability are outside this contract.

## Regression commands

```sh
dart test test/graph_test.dart
cd packages/harness_cli
dart test test/graph_cli_test.dart
```

The CLI tests kill the coordinator at ten boundaries and replay each run
twice. A separate process records the effect. The tests also cover unqueryable
effects, operator resolution, interrupted siblings, and competing coordinators.
The core suite checks isolate contention, byte identity and fail-closed capture.
The portable CLI test runs the pause and recovery example through the compiled
binary, with a snapshot-free manifest on Windows. The SIGKILL matrix runs on
macOS and Linux.
