# Second Milestone Design: Durable CLI Sessions

Status: architecture only. Nothing in this document is implemented yet. The
feature lands as one pull request, built test-first in the order of section 9.

Scope: pure Dart, no Flutter. A user supplies the task and points the CLI at a
workspace that already exists. A session holds many turns. It survives restarts
and can be observed by a second client, and recovering it never repeats an
effect. Out of scope: UI, new model protocols, new tools, changes to the
approval policy or other defaults, and secrets in the repository.

Terms:

- **Store**: a directory that holds many sessions.
- **Session**: one directory with an append-only `events.jsonl` file.
- **Turn**: one `Run` inside a session. Its `runId` is the turn id.
- **Request id**: an opaque string chosen by the client for each command that
  changes a session. It makes retries idempotent.
- **Cursor**: the `sequence` of the last event a client has seen. Sequences
  start at 1, have no gaps, and match the line number in `events.jsonl`.
- **Effect**: a tool that declares a diff (`write_file`, `edit_file`). Effects
  always require approval.

## 1. Observable CLI acceptance cases

Every row becomes a failing process-level test before implementation. Each
test runs `example/harness.dart` as a child process against temporary
directories and checks only exit codes, stdout structure, `events.jsonl` and
workspace bytes. `$H` stands for `dart run example/harness.dart`. Unless a row
says otherwise, the model is `--model scripted` (section 7.6).

### 1.1 Sessions and turns

| ID | Given | When | Then |
| --- | --- | --- | --- |
| A1 New | An existing workspace `W` with `note.txt` = `Status: draft` and an empty store `S` | `$H new --store S --workspace W` | Exit 0. Prints one session id. `S/<id>/events.jsonl` holds exactly one `sessionCreated` event with the canonical path of `W`. `W` is byte-identical |
| A2 Task | A1 | `$H send --store S --id <id> --decision approve --message 'replace draft with ready'` | Exit 0. Stdout shows `Accepted request <r> as turn <t>`, then the list, search, read and diff calls, the approval and the answer. `note.txt` = `Status: ready`. The log holds one `runStarted` carrying that message and request id |
| A3 List | A2 plus a second session created with `new` | `$H list --store S` | Exit 0. One line per session: id, workspace, turn count, last turn status (`completed` or `none`), unresolved count `0`. Sorted by the last sequence's file modification time, newest first. No file in `W` or `S` changes |
| A4 Open | A2 in a new process | `$H show --store S --id <id>` | Exit 0. Renders every recorded event, marked as history. The model is not called and no tool runs. `events.jsonl` and `W` are byte-identical and keep their modification times |
| A5 Follow-up from evidence | A2 | `$H send ... --message 'report'` | Exit 0. The scripted model answers from the `edit_file` result recorded in turn 1 and quotes its path, status and version. Turn 2 contains no `toolProposed` event. `note.txt` keeps its modification time. A unit test confirms that the history the model received contains turn 1's recorded `toolFinished` result verbatim |
| A6 Follow-up after denial | A fresh session in which turn 1 was denied (`--decision deny`, exit 2) | `send --message 'report'` | The answer reports `denied` for `note.txt`. The file is still `Status: draft` |
| A7 Continue after restart | A2, then the CLI process exits | A new process runs `send --message 'replace ready with done'` | Turn 2 reads the file again (`read_file` returns the version recorded by turn 1's `edit_file`), edits it once, and `note.txt` = `Status: done`. Turn 1's edit is not repeated: the log has exactly one `toolStarted` per `edit_file` call |
| A8 Unsupported task | Scripted model | `send --message 'translate everything'` | Exit 0. The answer lists the scripted grammar. No tools run |

### 1.2 Observation, cursors and reconnecting

| ID | Given | When | Then |
| --- | --- | --- | --- |
| B1 History page | A2 | `$H events --store S --id <id> --after 0` | Exit 0. Stdout is byte-identical to `events.jsonl`, one stored line per event |
| B2 Cursor | A2 with N events | `events --after k` for 0 ≤ k ≤ N | Prints exactly the lines `k+1..N`. `--after N` prints nothing. `--after N+1` or a negative cursor exits 1 with `Cursor beyond history` and prints no events |
| B3 Live | Process P1 runs `send --decision prompt` and is waiting at approval | Process P2 runs `events --after 0 --follow` | P2 prints `approvalRequested` while P1 is still waiting. After the test writes `y` to P1's stdin, P2 prints the remaining events up to `runFinished` as they become durable. P2 never prints a partial line |
| B4 Reconnect | B3. The test kills P2 after it has printed sequence k | P3 runs `events --after k --follow --stop-after-run` | P2's output followed by P3's output is byte-identical to `events.jsonl` at the end of the turn: no gap and no duplicate. P3 exits 0 after printing `runFinished` |
| B5 Library client | B3 | A pure Dart test subscribes with `SessionFeed(dir).events(after: k)` and cancels and resubscribes in the middle of the turn | Same guarantee as B4. Sequences seen are strictly increasing by 1 |
| B6 Crashed tail | A log whose last line is cut off (no trailing newline) | `events --after 0` | Prints only the complete lines. It never truncates or rewrites the file, because readers do not write |

### 1.3 Cancellation, duplicates and concurrency

| ID | Given | When | Then |
| --- | --- | --- | --- |
| C1 Cancel from another client | P1 waits at approval (B3) | `$H cancel --store S --id <id>` from P2 | P2 exits 0 with `Cancel requested for turn <t>`. P1 records `cancelRequested`, then `toolFinished{status: cancelled}` and `runFinished{status: cancelled}`, and exits 3. `note.txt` is unchanged. No `approvalDecided` and no `toolStarted` are recorded |
| C2 Cancel when idle | No active turn | `cancel` | Exit 0 with `No active turn`. The log is unchanged |
| C3 Interrupt | P1 waits at approval | SIGINT to P1 (POSIX), or `cancel` on Windows | Same records as C1. Exit 3 |
| C4 Duplicate request, finished | A2 finished with request `r` | `send --request-id r` with the same message | No new events. Prints `Request r already accepted as turn <t>: completed` with the recorded answer. Exits with the recorded outcome's code (0) |
| C5 Duplicate request, different input | A2 | `send --request-id r --message 'other'` | Exit 1 with `Request id r was used for different input`. No new events |
| C6 Duplicate request, active | P1 runs request `r` and waits at approval | P2 sends request `r` with the same message | P2 exits 6 with `Request r already accepted as turn <t>: active`. One `runStarted` exists for `r` |
| C7 Concurrent different requests | No active turn | P1 and P2 start `send` for different request ids at the same moment. Both use `--decision prompt` with stdin held open | Exactly one becomes the active turn. The other exits 6 with `Session busy` and writes nothing. The log has exactly one `runStarted`, and sequences have no gaps |
| C8 Same process | One Dart process | Two `SessionWriter.open` calls on the same session directory | The second one fails with `SessionBusy`. The OS file lock alone does not cover this case (section 4.1) |
| C9 Duplicate cancel | C1 | `cancel --request-id c` twice | One `cancelRequested` event. The second call prints the existing record and exits 0 |

### 1.4 Crashes and reconciliation

The CLI honours one test hook: `HARNESS_TEST_EXIT_AFTER=<point>`. It calls
`exit(99)` right after the named point, skipping `finally` blocks and the
log's normal shutdown. The points are `approvalRequested`, `toolStarted` (the
event is durable, the effect has not run) and `effectApplied` (the effect
returned, but `toolFinished` was not appended). Tests also use `Process.kill`
with SIGKILL for the approval-pending case. The hook is inert unless the
variable is set and changes no default.

| ID | Crash point | On reopen (`show`) | On the next `send` | Resolution |
| --- | --- | --- | --- | --- |
| D1 Approval pending | SIGKILL while waiting at the prompt | The session reopens paused at the approval. It is asked again, and nothing runs without a new decision | Under the lock, it appends `runPaused{reason: awaitingApproval, recovered: true}` with a `toolCalls` checkpoint holding the undecided call. A new message reports the pause instead of starting a turn. Resuming proposes the call again, re-evaluates policy and waits for an explicit decision; the old request is never treated as decided. File unchanged until approved | Automatic, because the absence of a durable `toolStarted` proves no effect started |
| D2 Write started, result unknown | `toolStarted` | `Unresolved write: note.txt (expected <v0>, proposed <v1>, now <v0>)` | Exit 5 with `Unresolved effect <callId> blocks this session; run resolve`. Nothing is appended, and no model call or tool runs | `resolve --call <callId>` records `toolReconciled{outcome: notApplied, observedVersion: v0}`. Turn 1 is closed as interrupted. The next `send` proceeds and the model sees the reconciled result. The edit is **not** retried |
| D3 Write applied, result unknown | `effectApplied` | Same as D2 with `now <v1>` | Exit 5 as in D2 | `resolve` records `outcome: applied, observedVersion: v1`. The file is not touched again |
| D4 Diverged | D2, then the user edits `note.txt` by hand | `now <v2>` | Exit 5 | `resolve` records `outcome: diverged, observedVersion: v2`. A later edit must read the file again, because `expectedVersion` would conflict |
| D5 Completed write | Kill after `toolFinished{ok}`, before `runFinished` | History shows the completed write and the turn as interrupted | Appends only `runFinished{status: interrupted, recovered: true}`, then the new turn. The model sees the recorded `ok` result. The file is written once |
| D6 Same workspace, other session | D2 in session X; session Y in the same store uses the same canonical workspace | `send` to Y | Exit 5 naming session X and its call. Y is unchanged until X is resolved |
| D7 Partial line | The log ends in a partial line (a crash during an append) | `show` ignores the partial tail | The writer truncates the file to the last newline under the lock before its first append. Sequences continue with no gaps | Automatic, because a partial line never committed |

Reconciliation never retries, never approves and never runs a tool. Only a new
model proposal followed by a new approval can change the file again.

### 1.5 Milestone 1 compatibility

| ID | Given | When | Then |
| --- | --- | --- | --- |
| E1 Demo unchanged | Milestone 1 commands from the README | Run them as written | Same output, exit codes and files. The existing `test/demo_test.dart` passes unmodified |
| E2 Open a legacy log | A session directory created by `example/demo.dart run` | `$H show --session <dir>` and `$H events --session <dir> --after 0` | Renders the legacy history. `events` is byte-identical to the file |
| E3 Continue a legacy log | E2 | `$H send --session <dir> --workspace <ws> --message report` | Appends `sessionAttached{workspace}` once, then a normal turn whose model history contains the legacy turn's recorded results. Later sends may omit `--workspace` |
| E4 Legacy unresolved | The legacy log from `demo_test` with a cut-off `toolStarted` | `send --session ...` | Exit 5. Then `resolve` works as in D2 or D3 |
| E5 Demo reads new logs | A session written by `harness.dart` | `dart run example/demo.dart replay --session S/<id>` | Exit 0. Unknown event types are printed by name, as the existing default does |
| E6 Live mode | `OPENAI_API_KEY` set (test tagged `live`) | A2, A5 and A7 with `--model live --provider openai` | The same events and file outcomes. Each follow-up request contains the prior assistant tool calls with matching `tool` messages and prior answers as assistant `content`. `OPENAI_BASE_URL` and `OPENAI_MODEL` behave as in milestone 1 |

### 1.6 Exit codes

Codes 0–4 keep their milestone 1 meanings: completed, error, denied, cancelled
and conflict. Two codes are new:

- **5**: blocked by an unresolved effect.
- **6**: session busy, or a duplicate of a request that is still active.

`show`, `list`, `events`, `cancel` and `resolve` exit 0 on success and 1 on
error.

## 2. Recovery state table

`Transcript.fold(events)` (section 7.2) derives the state of every tool call
and turn from the log alone. Readers (`show`, `list`, `events`) only display
it. Recovery records are appended only by a lock holder (`send`, `resolve`),
and only for states whose outcome the log proves.

| Last durable record for the call | Derived state | Effect possible? | `show` | Next `send` | `resolve` |
| --- | --- | --- | --- | --- | --- |
| `toolProposed` only (crash before approval, or a later call in the same model reply) | `notStarted` | No | `Not started` | Appends `toolFinished{status: notStarted, recovered: true}` | Not needed |
| `approvalRequested` | `approvalPending` | No | `Waiting for approval` | Not closed. When it belongs to the latest interrupted turn, the turn is paused with `runPaused{reason: awaitingApproval, recovered: true}` and the call is asked again on resume. Otherwise `toolFinished{status: interrupted, recovered: true}` | Not needed |
| `approvalDecided{approved: true}` without `toolStarted` | `approvedNotStarted` | No: `toolStarted` is durable before every effect | `Approved, not started` | Appends `toolFinished{status: interrupted, recovered: true}`. The approval is **not** reused | Not needed |
| `approvalDecided{approved: false}` without `toolFinished` | `deniedUnrecorded` | No | `Denied` | Appends `toolFinished{status: denied, recovered: true}` | Not needed |
| `toolStarted`, read-only tool | `readInterrupted` | No: reads have no effect | `Interrupted read` | Appends `toolFinished{status: interrupted, recovered: true}` | Not needed |
| `toolStarted`, effecting tool | `unknown` | Maybe | `Unresolved write` with the expected, proposed and current version | **Refused, exit 5.** Nothing is appended | Appends `toolReconciled{outcome, observedVersion, expectedVersion, proposedVersion, requestId}` |
| `toolReconciled` | `reconciled` | Known | Outcome and versions | Proceeds. The model receives `{status: unknown, reconciliation: <outcome>, version: <observed>}` | Duplicate: no-op, exit 0 |
| `toolFinished` | `finished` | Recorded | Result | Proceeds | Not needed |

Turn states:

| Last durable turn record | State | Next `send` |
| --- | --- | --- |
| `runFinished` | Finished with its status | Proceeds |
| `runStarted` with no `runFinished`, and the writer lock is free | `interrupted` (the writer died) | First closes the calls as in the table above. Then it appends `runFinished{status: interrupted, recovered: true}`, unless an `unknown` call remains (exit 5) or the turn stopped at an undecided approval, which becomes `runPaused{reason: awaitingApproval}` |
| `runStarted` with no `runFinished`, and the writer lock is held | `active` | Exit 6 |
| `sessionCreated` or `sessionAttached` only | Idle | Proceeds |

Reconciliation outcome rules. Versions are SHA-256 of the file bytes, or
`absent` when no file exists:

| Observed version | `edit_file` (expected `v0`, proposed `v1`) | `write_file` (expected `absent`, proposed `v1`) |
| --- | --- | --- |
| Equals `v1` | `applied` | `applied` |
| Equals `v0` (and `v0` ≠ `v1`) | `notApplied` | `notApplied` |
| Anything else (including `absent` for an edit) | `diverged` | `diverged` |

If `v0` equals `v1`, the edit was a no-op and the outcome is `applied`. The
workspace is the same either way. `resolve` reads the file through
`Workspace` only. It never writes, and it never resolves a call that is not
`unknown`.

## 3. Durable history boundaries

The log is the only source of truth. A fact exists once its line, including
the trailing newline, is flushed with `RandomAccessFile.flushSync`, which
calls fsync or `FlushFileBuffers`. The runtime waits for that flush before
taking the next step.

| Boundary | Before it is durable | After it is durable |
| --- | --- | --- |
| `sessionCreated` | The session does not exist. `new` can be repeated | The session can be listed and opened |
| `runStarted{requestId, message}` | The request was never accepted. A client may retry with the same request id | The request is accepted. Retries are deduplicated (C4, C6). Stdout prints `Accepted` only after this point |
| `approvalRequested` | No decision was recorded | A crash here recovers as a pause that asks again (`approvalPending`) |
| `toolStarted` | The effect has not begun | The effect may have happened. Only a recorded `toolFinished` or `toolReconciled` closes it |
| `toolFinished` | The model has not seen the result | The result is evidence for every later turn |
| `cancelRequested` | The cancel file may exist but has not been acted on | The token is cancelled. A started effect still runs to completion (milestone 1 rule) |
| `toolReconciled` | The call is `unknown` and blocks the session | Evidence is recorded and dependent work may continue |
| `runFinished` | The turn is active or interrupted | The turn has a terminal status |

What crosses into the next turn's model history (`Transcript.modelHistory`):

- **Included**: each turn's user message; the assistant tool calls of each model
  reply (name, arguments, provider id); each call's recorded result, including
  denied, cancelled, conflict, interrupted, notStarted and reconciled; and each
  completed turn's answer as `{role: assistant, text}`. Every tool call in the
  history has exactly one result, which OpenAI-compatible APIs require.
- **Excluded**: diffs, approval events, `cancelRequested`, the `kind` and
  `text` of `modelResponded`, partial lines, and anything read from the
  workspace after the fact. Prior tools are never executed again to rebuild
  context.
- **No truncation or summarization** in this milestone. Long sessions grow the
  prompt. This limit is named, not solved.

What crosses to observers: every committed line, byte for byte and in sequence
order. Nothing else, so no in-memory or streaming-only state.

## 4. Multi-client locking and dedup protocol

### 4.1 Writer lock

Each session has exactly one writer at a time. Readers never lock and never
write.

1. **In-process guard.** `SessionWriter.open` first claims the canonical
   session path in a static `Set<String>`. If the path is already claimed, it
   throws `SessionBusy` (C8). POSIX `fcntl` locks belong to the process, so
   without this guard a second open in the same process would succeed.
2. **Cross-process lock.** It opens `<session>/writer.lock` and calls
   `lockSync(FileLock.exclusive)` (non-blocking). If that fails, it retries 5
   times at 50 ms intervals, then throws `SessionBusy` (exit 6). The OS
   releases the lock when the holder dies, so stale locks cannot occur. The
   lock lives in a separate file because Windows byte-range locks would
   otherwise block readers of `events.jsonl`.
3. **Repair.** Under the lock, it truncates `events.jsonl` to its last newline
   (D7). It then counts lines to set `length`, and checks that line *i* has
   `sequence == i`. A mismatch is a corrupt log: exit 1 and no write.
4. **Hold the lock for the whole turn.** `send` holds the lock from the dedup
   check through `runFinished`. `resolve` holds it only for its records.
5. **Probe.** `list` and `show` find out whether a turn is active or
   interrupted by briefly taking `FileLock.shared` and releasing it at once.
   The retry in step 2 absorbs the short window in which a probe holds the
   lock.

### 4.2 `send` sequence

```
read-only pre-check:  requestId already in log? -> report (C4/C5/C6), no lock taken
acquire writer lock   (fail -> SessionBusy, exit 6, nothing written)
repair tail, fold transcript
requestId in log now? -> release, report as duplicate
any unknown effect in this session, or in a store sibling with the same canonical workspace? -> exit 5
append recovery records (section 2) for an interrupted turn
append runStarted{requestId, message}       <- acceptance boundary
run the turn (model history = Transcript.modelHistory)
append runFinished; delete this turn's control files; release lock
```

Request ids default to a fresh `newId()`. Automation should pass
`--request-id` so a retry after a lost connection or crash is safe. Dedup
compares the request id first, then the SHA-256 of the UTF-8 message. Dedup
state is the log itself, so it survives crashes without a separate index.

### 4.3 Cancellation across processes

- `cancel` needs no writer lock. It folds the log to find the active turn `t`.
  It then creates `<session>/control/cancel-<t>-<requestId>.json` exclusively.
  If no turn is active, it prints `No active turn` and exits 0.
- The turn holder polls `control/` every 100 ms. It also listens for SIGINT.
  On a match, it appends `cancelRequested{turnId, requestId}` once per request
  id and cancels the `Cancellation` token. Files for other turns are deleted
  without effect.
- The prompt reads stdin as an async line stream, not with `readLineSync`, so
  polling keeps running while approval is pending.
- If the turn ended before the file was noticed, the file is removed at
  `runFinished`. `cancel` exits 0 either way. The log shows whether
  cancellation took effect.

### 4.4 Cursor feed

`SessionFeed(dir).events(after: k, follow: bool)`:

- It reads committed lines only. It tracks the byte offset after the last
  newline it has consumed and never yields bytes past the last newline.
- It checks that each yielded event has `sequence == previous + 1`. Otherwise
  it fails loudly instead of skipping or repeating.
- To start from cursor `k`, it scans lines from the beginning. There is no
  offset index in this milestone.
- In follow mode, it polls the file length every 50 ms. It does not use
  `File.watch`, which behaves differently on Linux, macOS and Windows.
  `--stop-after-run` ends after the first `runFinished` with a sequence above
  the starting cursor.
- The CLI prints each raw stored line unchanged, so reconnecting tests can
  compare bytes (B4).

## 5. Session store layout

```
<store>/
  <sessionId>/              # directory name = sessionId of the first event
    events.jsonl            # append-only, one JSON object per line
    writer.lock             # empty, used only for OS locking
    control/                # cancel request files, consumed by the lock holder
```

`--session <dir>` addresses any single session directory, including a
milestone 1 one, without a store. `--store S --id X` is equivalent to
`--session S/X`. Cross-session unknown-effect checks (D6) apply only within a
store.

## 6. Concrete demo commands

POSIX shell, from the repository root, Dart 3.14.2.

```sh
dart pub get --enforce-lockfile
d=$(mktemp -d); mkdir "$d/work"; printf 'Status: draft\n' > "$d/work/note.txt"
H="dart run example/harness.dart"

id=$($H new --store "$d/store" --workspace "$d/work")
$H send --store "$d/store" --id "$id" --decision approve --request-id t1 \
  --message 'replace draft with ready'                       # exit 0
cat "$d/work/note.txt"                                        # Status: ready
$H send --store "$d/store" --id "$id" --request-id t1 \
  --message 'replace draft with ready'                       # duplicate, no new turn
$H send --store "$d/store" --id "$id" --message report       # answer cites the recorded version
$H list --store "$d/store"
$H show --store "$d/store" --id "$id"

# Live observation: terminal 2 follows while terminal 1 waits at the prompt.
$H send --store "$d/store" --id "$id" --message 'replace ready with done'   # terminal 1
$H events --store "$d/store" --id "$id" --after 0 --follow                  # terminal 2
# Stop terminal 2 at sequence k, then resume without gaps or duplicates:
$H events --store "$d/store" --id "$id" --after k --follow --stop-after-run
$H cancel --store "$d/store" --id "$id"                                     # terminal 2; terminal 1 exits 3

# Crash with a durable write start and an unknown result, then reconcile.
HARNESS_TEST_EXIT_AFTER=effectApplied $H send --store "$d/store" --id "$id" \
  --decision approve --message 'replace ready with done' || test "$?" -eq 99
$H show --store "$d/store" --id "$id"                         # Unresolved write ... now <v1>
$H send --store "$d/store" --id "$id" --message report || test "$?" -eq 5
$H resolve --store "$d/store" --id "$id" --call <callId>      # records outcome: applied
$H send --store "$d/store" --id "$id" --message report       # cites the reconciled evidence

# Milestone 1 log, continued by the new CLI.
dart run example/demo.dart init --workspace "$d/m1" --session "$d/m1s"
dart run example/demo.dart run --workspace "$d/m1" --session "$d/m1s" --decision approve
$H send --session "$d/m1s" --workspace "$d/m1" --message report
dart run example/demo.dart replay --session "$d/m1s"

# Optional live mode (same flags as milestone 1).
$H send --store "$d/store" --id "$id" --model live --provider openai \
  --message 'Find the word done in note.txt and change it to shipped.'
```

## 7. Implementation choices

These are named so that review can reject them explicitly.

### 7.1 Package layout and the CLI entry point

- One package. The new host CLI is `example/harness.dart`.
- `example/demo.dart` stays byte-identical, so milestone 1 behavior cannot
  regress.
- Shared CLI helpers are not extracted in this milestone.

### 7.2 `lib/transcript.dart` (new, no `dart:io`)

`Transcript.fold(Iterable<Json>)` is a pure fold that returns:

- turns, call states and request ids with their message hashes;
- `unresolved` calls;
- `recoveryRecords()`, the events to append for an interrupted turn;
- `modelHistory()`.

The CLI and the tests both use it. Its unit tests cover every row of
section 2.

### 7.3 `lib/session.dart`

- `Session` keeps its milestone 1 `start` and `history` API.
- New: `SessionStore(dir)` with `create(workspace)`, `list()` and
  `resolveId()`.
- New: `SessionWriter.open(dir)`, which implements `EventLog` and covers the
  lock, repair and length initialization of section 4.1.
- New: `SessionFeed(dir).events(after:, follow:)`.
- The session id of an existing log is read from its first event, never
  generated again. This fixes milestone 1's per-process `newId()` for reopened
  logs.

### 7.4 `lib/runtime.dart`, additive only

`Run` gains these optional parameters:

- `history` (`List<Json>`, the seed transcript, default empty);
- `requestId` (written to `runStarted`);
- `beforeEffect` and `afterEffect` callbacks (used by the test hook and the
  cancel poller).

`sequence` comes from `log.length + 1`, as before. Event names and the
`schemaVersion: 1` field stay the same. New event types
(`sessionCreated`, `sessionAttached`, `cancelRequested`, `toolReconciled`)
and new fields (`requestId`, `recovered`) are additive, and readers ignore
unknown types and fields.

The model callback signature `Model` and the `Reply` type are unchanged, so
this is not model protocol work.

### 7.5 `lib/openai.dart` compatibility fix

An assistant history entry without `calls` and without `providerId` is
encoded as `{role: assistant, content: text}`. Today it would be encoded as an
empty tool call.

No other adapter change is made: no new fields, endpoints or defaults.

### 7.6 Scripted model (`example/scripted_agent.dart`)

A deterministic interpreter for a two-form grammar:

- `replace <old> with <new>` runs `list_dir`, `search_text <old>`, `read_file`
  on the first match, then `edit_file` with the recorded version.
- `report` answers only from the most recent `write_file` or `edit_file`
  result in history, whether recorded or reconciled, and makes no tool calls.

Anything else gets an answer that names the grammar. Live mode accepts
arbitrary tasks.

### 7.7 `lib/workspace.dart`

`Workspace.observe(path)` returns `{version}` or `{version: absent}` through
the same containment checks. `resolve` uses it, and it is not exposed as a
model tool.

### 7.8 Defaults and policy

Unchanged:

- Every effect needs a per-call approval.
- `--decision` defaults to `prompt`.
- There is no turn cap and no default store location: `--store` or
  `--session` is required.
- No credentials are read except in live mode.

### 7.9 Durability, locking, polling and ids

- **Durability**: `RandomAccessFile` in append mode, with `writeStringSync` of
  the line followed by `flushSync()` for each event. The file stays open for
  the duration of the writer.
- **Locking**: `RandomAccessFile.lockSync` on `writer.lock`, plus an
  in-process `Set<String>` of canonical paths.
- **Polling**: 50 ms for feeds and 100 ms for cancel control files. No
  `File.watch`.
- **Ids and hashes**: opaque 128-bit hex ids from `newId()`. SHA-256 for file
  versions and message hashes.

## 8. Tests

Every test runs offline except the `live` tag.

- `test/transcript_test.dart`: every row of section 2, model-history shape,
  dedup lookup and legacy logs.
- `test/session_store_test.dart`: A1, A3, A4, B6, C8 and D7, with lock retry,
  repair and sequence validation.
- `test/feed_test.dart`: B1, B2 and B5, with a writer appending from another
  isolate.
- `test/harness_cli_test.dart`: A2, A5–A8, B3, B4 and C1–C7, C9, as
  processes. Concurrency tests keep `--decision prompt` stdin open so a turn
  stays active, which makes the timing deterministic.
- `test/crash_test.dart`: D1–D6 using `HARNESS_TEST_EXIT_AFTER` and SIGKILL,
  checking file bytes and the absence of repeated `toolStarted`.
- `test/compat_test.dart`: E2–E5. `test/demo_test.dart` stays as is (E1).
- `test/provider_test.dart` additions: E6's message shape with a fake
  `request`. The credentialed run is tagged `live`.

The release gate stays the same: `dart format --output=none
--set-exit-if-changed .`, `dart analyze --fatal-infos` and `dart test` on
Linux, macOS and Windows. On Windows, SIGINT is replaced with `cancel` and
SIGKILL with `Process.kill`.

## 9. Delivery order inside the single pull request

Each step is a commit that starts from a failing test:

1. Transcript fold and recovery table.
2. Writer lock, repair and reopen.
3. Multi-turn `send` and follow-up history.
4. Feed and cursors.
5. Dedup and concurrency.
6. Cancellation across processes.
7. Crash hook and reconciliation.
8. Legacy compatibility and the OpenAI history fix.
9. README section with the demo commands of section 6.

## 10. Out of scope and limits

- Answering approvals from a second client.
- A network transport.
- Standing approvals.
- Prompt truncation or summarization.
- An offset index for large logs.
- Locking on network file systems, where advisory locks may be unreliable.
- Detecting changes to the workspace made outside the harness, beyond the
  version checks of milestone 1.
- Flutter bindings.
- New tools or model protocols.
