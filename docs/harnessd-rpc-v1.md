# harnessd RPC v1

`harnessd` serves one local session store. `daemon.ping` returns
`{"version":1,"pid":123}`. A v1 client accepts additive object fields and
event kinds. Clients must support the method and field contracts below to use
the corresponding features. An older v1 build can return `-32601` for
scheduling methods. The engine API for embedding is
`package:flutter_agent_harness/engine.dart`.

## Connection and authentication

Read `daemon.json` from the canonical store. It contains the integer
`version`, integer `pid`, and either a Unix `socket` path on macOS and Linux
or a Windows IPv4 loopback `port`. Use HTTP/1.1 on that socket or port. Never
log or forward `daemon.token`. Its contents are 64 lowercase hexadecimal
characters that serve as the UTF-8 HMAC key.

Sign each request with a fresh nonce of 32 lowercase hexadecimal characters.
Let `challenge` be the current Unix time in milliseconds, a dot, and the
nonce. Set `x-harness-auth` to `challenge`, a dot, and the lowercase hex
HMAC-SHA256 of these five UTF-8 lines joined by LF, with no final LF.

1. Challenge
2. HTTP method
3. URI path followed by the literal `?`
4. The raw query string without the leading `?`, empty when absent
5. The lowercase hex SHA-256 of the exact request body bytes

An authenticated response carries `x-harness-proof`, the lowercase hex
HMAC-SHA256 of `response\n` followed by the challenge. Verify the proof before
using the response. The server rejects requests outside a 60-second clock
window and repeated nonces. Keep both the connection and token local.

## Request and response

POST UTF-8 JSON to `/rpc`. Use JSON-RPC 2.0 with named `params`. The request
body is limited to 8 MiB. Batches accept 1–64 entries. Notifications omit
`id` and receive no JSON-RPC reply. A notification-only request returns
HTTP 204. Authentication failure returns HTTP 401. An oversized body returns
HTTP 413.

Errors use the JSON-RPC `error` envelope. `-32700` is parse failure,
`-32600` invalid request, `-32601` unknown method, `-32602` invalid parameters
or rejected operation, `-32001` a busy session, execution or task ledger,
`-32000` a daemon operation error, and `-32603` an internal failure.

| Method | Named parameters | Result |
| --- | --- | --- |
| `daemon.ping` | None | `{version, pid}` |
| `daemon.stop` | None | `{stopping: true}`, followed by shutdown |
| `session.turn` | `sessionId, requestId, text, cwd, config, model, permissionMode, resume, images`. Optional `addTokens, addCost, sandboxEnabled` | `{turnId, status, code, answer, duplicate, cursor}` |
| `session.cancel` | `sessionId, requestId` | Boolean indicating the matching active turn was signaled |
| `session.steer` | `sessionId, text` | Boolean indicating the controller accepted the call |
| `approval.submit` | `sessionId, approvalId, payloadDigest, origin: {sessionId, runId, toolCallId}, grant`. Optional `reason` | `{receipt}`, including `applied`, `duplicate`, `conflict`, `expired`, `invalid` and `cancelled` |
| `question.submit` | `sessionId, questionId, answer`. Optional `taskId` | Boolean indicating the answer was accepted |
| `task.list` | `sessionId` | Array of current and historical task records |
| `task.workItems` | `sessionId` | Work-item receipts, pending actions and accepted current deliverables |
| `task.status` | `sessionId, taskId` | Task record |
| `task.cancel` | `sessionId, taskId` | Resulting task record |
| `task.message` | `sessionId, taskId`, plus `text` or `questionId, answer` for a delegated input request | `{taskId, accepted}` |
| `task.approve` | `sessionId, taskId, requestId`, optional `optionId` | `{accepted: true}`. Omit `optionId` to decline an external approval |
| `task.merge` | `sessionId, taskId, reviewedTree` | `{commit}` |
| `schedule.list` | None | Array of schedule records |
| `schedule.add` | `workspace, prompt, everySeconds, maxRuns`. Optional `config` and one of `model, profile` | Schedule record |
| `schedule.pause` | `scheduleId` | Schedule record |
| `schedule.delete` | `scheduleId` | `{deleted}` |
| `exec.run` | `execId, cwd, flags, words, images` | `{code, cursor}` |
| `exec.cancel` | `execId` | `true` |
| `exec.release` | `execId` | `true` |

Identifiers, paths, enum values and text are strings unless specified.
`resume` is boolean. `images` and `words` are arrays of strings. `flags`
maps CLI flags to string values. `addTokens` and `addCost` are integers with
cost expressed in microdollars. `execId` is 32 lowercase hexadecimal
characters. Exec clients attach the stream before invoking `exec.run` and
release it after processing the returned cursor.

`session.turn.permissionMode` accepts exactly `default`, `acceptEdits`, `plan`,
or `bypassPermissions`. Names are case-sensitive. Optional `sandboxEnabled`
is a boolean override for the config's `sandbox.enabled`. The same policy
decisions and approval scopes apply whether the OS sandbox is active,
disabled, or unavailable. `exec.run` accepts the CLI flags
`--permission-mode`, `--sandbox`, and `--no-sandbox` in its flags map.
Permission mode values use the same names as `session.turn`. Pass a switch as
the string `"true"`, or omit it. Unknown flags, invalid switch values, and
combining `--sandbox` with `--no-sandbox` return `-32602` before execution.

Task records include `taskId, sessionId, taskTitle, target, state, sequence`
and may contain `approval`, `input`, `artifacts`, `output`, `answer` or an
`external` observation with its adapter-supplied `data`. States are
`queued`, `dispatching`, `running`, `waiting_approval`, `waiting_input`,
`succeeded`, `failed`, `timed_out` and `cancelled`. On live external
tasks, `pollCount` reflects the watcher and `polling` indicates local
observation is active. `nextPollAt` is a UTC ISO 8601 timestamp and
`nextPollInMs` is the remaining integer duration when the response was
built. An absent or null countdown means there is no pending scheduled
poll in the snapshot. Push-only observations may have no countdown.

Schedules are store-scoped and available on macOS and Linux.
`schedule.add` accepts the named parameters above. An omitted or empty `flags`
object is accepted. A nonempty `flags` object or a value of another type
returns `-32602` before the daemon registers a schedule.

Records include
`id, workspace, everySeconds, maxRuns, runs, paused, nextFireAt` and after a
claim also `lastFireAt, lastStatus, lastExitCode, lastSessionId`. Times are UTC ISO 8601.
`nextFireAt` is null after pause or exhaustion. The manager claims each fire
before invoking the host. The first run is due one interval after creation.
Missed occurrences coalesce, and instances of the same schedule never
overlap. A claimed run left unresolved at shutdown or crash is reported as
`interrupted` on restart. The claim counts toward `maxRuns`. Pause and delete
prevent future runs and let a claimed run finish. Scheduled executions use a
separate engine in `plan` mode. A run's `sessionCreated` journal row contains `schedule: {id, occurrence}` with a
one-based occurrence. `lastSessionId` remains null until the latest run has
a session. Restart recovery restores that ID from the journal if admission
was interrupted before the schedule recorded it. Open the session by ID to
read its result.


## Event stream and reconnect

GET `/events?sessionId=ID` or `/events?execId=ID`. Supply the optional
`after` query parameter or `Last-Event-ID` header for replay. The authenticated
SSE stream sends JSON objects with a `kind` and an integer `cursor`. The SSE
`id` repeats the cursor. Ignore comment frames.

The current replay window contains at most 256 frames and 8 MiB. On attach,
available frames after the requested cursor precede `ready`. The `ready`
frame contains the current cursor, nullable `requestId` and `prompt`, and
optionally `externalIntervention`. Use `ready.prompt` as the authoritative
current prompt. Earlier approval, question, dismissal and intervention
frames are omitted from replay. A live `approval` or `question` carries
`value`. A live `dismiss` clears that prompt.

`ready.sandbox` contains the most recent daemon sandbox verification for the
session, when available. When preparing a turn, the daemon sends a live
`sandbox` frame carrying the same field. It contains `enabled` and `available`
booleans and a `mechanism` string, with optional `reason` and `warning` strings.
Use the `ready` snapshot on reconnect. Earlier sandbox frames are omitted from
replay.

Session frames include `started` and `ended` with `requestId`, `event` with
a journal row in `value`, `delta`, `answer`, `notice`, `usageFooter`,
`usageReport` with `text`, `info` with `title` and `value`,
`finishStream`, `cancelled` with `steps` and `externalIntervention` with
`value`. Exec frames use `stdout` and `stderr` with `text`.

The replay cursor is scoped to the daemon lifetime and stream. Rebuild
history from the durable session journal after restart or a missed replay
window, and query `task.list` for the current tasks. The stream can detach
without cancelling the turn or its watchers. The daemon resumes an eligible
parent from the durable watch and session records when a result arrives.
