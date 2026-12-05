# Fourth Milestone Design: Native Model Protocols and Long-Running Tasks

Status: architecture only. Nothing in this document is implemented yet. The
feature lands as one pull request on top of `main` at `4e87f5c` (the third
milestone, `docs/third-milestone.md`). It is built test-first in the order of
section 14, starting from the failing acceptance tests W1 (section 1.1) and L1
(section 1.2).

Scope: pure Dart, no Flutter. The durable coding agent from milestone 3 gains
a provider-neutral streaming model contract, three native provider adapters,
mid-run input, durable questions to the user, context budgeting with
compaction, and host-declared budgets with pause and resume. Out of scope:
multi-agent orchestration (milestone 5; only the budget ledger primitive is
prepared here), provider-hosted tools (web search, code execution, file
search), multimodal input, explicit prompt-cache control, a network transport
for clients, OS-level sandboxing, and Flutter bindings.

## 0. Locked product decisions

These come from the roadmap and the product owner. The implementation must not
alter them, and review must reject any change that does.

1. **Provider-neutral streaming contract.** Neutral messages, content blocks,
   tool calls, tool results, usage, stop reasons, retryable versus fatal
   errors, and cancellation. Streamed text deltas, completed messages and
   failed or incomplete attempts are distinct. An incomplete or aborted
   streamed response never enters the effective conversation history as a
   completed answer. A tool call never executes before its streamed arguments
   are completely assembled and validated. Provider-specific continuation data
   stays inside its adapter, and the durable session log stays
   provider-neutral. Removing any one provider adapter module leaves the core
   and the other two adapters compiling and passing their tests.
2. **Three native adapters.** OpenAI (the existing Chat Completions
   compatibility is preserved, and the Responses API is added with streaming
   and tool use), Anthropic Messages (`/v1/messages`) and Gemini
   (`generateContent` / `streamGenerateContent`). Wire-level fixture tests run
   the same read-and-edit task against a local mock HTTP server for every
   adapter. Live tests are gated on `OPENAI_API_KEY`, `ANTHROPIC_API_KEY` and
   `GEMINI_API_KEY`. Verification against a compatible gateway is recorded
   separately from verification against the native endpoint.
3. **Inputs.** Normal input, mid-run steering, queued follow-ups and
   host-injected authorized context are distinct. Each records its origin,
   visibility, effective boundary and cancellation outcome in durable events.
   `ask_user` has a question id, prompt and options, responder, expiry, and a
   durable waiting state that a restarted CLI or a second client can inspect
   and answer to resume the run.
4. **Context.** Request size is estimated against the configured context
   window. On overflow, retrievable large tool outputs are omitted first
   (keeping durable references), then older history is compacted into a
   structured summary that records the covered sequence range, preserves the
   user's original constraints and the active task state, and never splits a
   tool call from its result. An authorized `history_search` tool reads
   pre-compaction text within the session. A failed compaction has an
   explainable recovery path and never corrupts or drops history.
5. **Budgets.** Interactive runs keep **no default turn cap**; `maxTurns` stays
   opt-in. Hosts may declare a cumulative token budget, an estimated cost
   budget, a wall-clock deadline and stall detection. Hitting one pauses the
   run cleanly and durably records the reason, the usage spent and the
   remaining state. A top-up or extension resumes from the exact checkpoint
   without executing completed writes again. A reserve, settle and release
   ledger primitive is included, and estimates are labeled wherever a hard
   upper bound cannot be proven.
6. **Compatibility.** `example/demo.dart` (milestone 1), the
   `example/harness.dart` contract (milestone 2), the milestone 3 tool set,
   tiers, persistent workspace rules and `run_command` jobs, and every existing
   JSONL session log keep working unchanged.

## Design rules

These rules follow from the decisions above. Every section below applies them.

- **R1. The log decides what the model sees.** Every model request built by the
  streaming path is a pure function of (a) committed session events, (b) the
  run configuration recorded in `configSnapshot` and `constraintsDeclared`,
  and (c) the adapter's own continuation store. Rebuilding a request after a
  restart produces the same request body, byte for byte.
- **R2. Deltas are observable, never evidence.** Streamed text is durable for
  observers (`modelOutputDelta`) but is excluded from every model history,
  answer and summary. Only `modelResponded` from a completed attempt counts.
- **R3. Pauses and boundaries.** Steering, budget checks, deadline checks,
  compaction and pauses happen only at *boundaries*: before a model request,
  or between two tool calls of the same model reply. No boundary exists
  between `toolStarted` and `toolFinished`. A started effect always runs to
  completion and is recorded, as in milestones 1 to 3. The only things that
  interrupt work in flight are cancellation of `exec` effects (milestone 3) and
  aborting a model attempt that is still streaming.
- **R4. Pairs are atomic.** A tool call and its result enter or leave the model
  view together. Elision replaces a result's payload with a stub, but keeps the
  pair. Compaction cuts only at unit boundaries (section 5.3).
- **R5. Fail closed and explain.** Unknown provider fields, unparseable
  streams, invalid summaries and unverifiable budgets fail toward "do not
  execute" and "do not drop history". Every such outcome is a durable event
  with a reason code that `show` renders.
- **R6. The legacy path is frozen.** `Run(model: ...)` with the milestone 1
  `Model` callback, `--model scripted`, and `OpenAiModel` keep their exact
  event sequences and request bodies. New fields appear only on the new
  streaming path.

## Terms

Terms from milestones 1 to 3 keep their meaning. New terms:

- **Model client**: an implementation of `ModelClient` (section 8.1). The
  milestone 1 `Model` callback is the **legacy model**.
- **Adapter**: a model client for one provider API. The adapter ids are
  `openai-chat`, `openai-responses`, `anthropic` and `gemini`. The CLI provider
  names are `openai` (= `openai-chat`), `openai-responses`, `anthropic` and
  `gemini`.
- **Adapter module**: the files that implement one provider family. The
  `openai` module holds both OpenAI adapters (section 13.3).
- **Model step**: one iteration of the run loop that ends with one completed
  reply, or with no reply.
- **Attempt**: one HTTP exchange inside a model step. A step has one or more
  attempts. Each attempt has an opaque `attemptId`.
- **Boundary**: a point at which the loop may apply inputs, check constraints,
  reduce context or pause (rule R3). `B1` is before a model request. `B2` is
  before the proposal of a tool call.
- **Unit**: the smallest piece of model-visible history that compaction may
  remove (section 5.3).
- **Input**: text that a client or host supplies to a session. Its **kind** is
  `prompt`, `steer`, `queue` or `context`. Its **origin** says who supplied
  it. Its **visibility** is `model` or `host`.
- **Question**: one `ask_user` call that waits for a response.
- **Pause**: a non-terminal turn state recorded by `runPaused`. A paused turn
  holds no lock and no process. `resume` continues it.
- **Checkpoint**: the exact position at which a paused turn continues.
- **Continuation**: opaque, adapter-owned data that a provider needs to
  continue a conversation, for example encrypted reasoning items or thought
  signatures.
- **Elision**: replacing a large tool result in the model view with a stub that
  references the durable original.
- **Compaction**: replacing a prefix of the model view with a structured
  summary plus the user's preserved messages.
- **Ledger**: the reserve, settle and release accounting for a budget scope.
- **Bound**: `hard` when the provider enforces an upper limit on a quantity,
  `estimate` otherwise.

## 1. Observable acceptance cases

Every row becomes a failing test before implementation, as in milestones 2 and
3. `$H` is `dart run example/harness.dart`. Process tests check only exit
codes, stdout and stderr structure, `events.jsonl`, the files under the session
directory, the request bodies captured by the mock server, and workspace bytes.

### 1.0 Fixtures and test doubles

- **Workspace template** `test/fixtures/phase4/`: `note.txt` =
  `Status: draft\n`, and `log.txt` = empty. Tests generate `big.txt`
  (4000 lines of `line NNNN ` followed by 56 fixed characters, about 260 KB)
  at setup so the repository stays small.
- **Mock provider server** `test/support/mock_provider_server.dart`: an
  `HttpServer` bound to `InternetAddress.loopbackIPv4` on port 0. It records
  each request (method, path, query, headers with credential values replaced
  by `<redacted:N chars>`, and the raw body) and answers with a scripted
  response. Fault injection:
  `cutAfterEvents(n)`, `cutInsideToolArguments()`, `status(code, headers,
  body)`, `inStreamError(json)`, `stallFor(duration)`,
  `malformedLine()`, and `slowDeltas(interval)`.
- **Codecs**: each adapter's wire test file defines a codec that decodes a
  captured request into a neutral summary and encodes a neutral script step
  (text chunks, tool calls with argument fragments, stop reason, usage) into
  that provider's wire format. Codecs live in the adapter's own test file so
  that removing an adapter removes its codec (section 13.3).
- **Read-and-edit script** (shared, `test/support/wire_parity.dart`): step 1
  streams `I will search.` and calls `search_text {"query":"draft"}` with the
  arguments split into three fragments. Step 2 calls
  `read_file {"path":"note.txt"}`. Step 3 calls `edit_file {"path":"note.txt",
  "expectedVersion":<version from the read_file result found in the request>,
  "oldText":"draft","newText":"ready"}`. Step 4 streams
  `Changed note.txt from draft to ready.` in chunks of 8 characters. Every step
  reports usage `{input: 1000 + 100 * step, output: 50}`.
- **Golden projection** `test/fixtures/phase4/read_edit_projection.json`: the
  provider-neutral projection of the W1 turn. For each event it keeps `type`
  and these fields only: `modelResponded` → `kind`, `stopReason`, `content`,
  `calls[].name`, `calls[].arguments` (with the version replaced by
  `<version>`); `toolFinished` → `name`, `result.status`; `runFinished` →
  `status`, `answer`. It drops ids, sequences, timestamps, usage numbers and
  `modelOutputDelta` events. Every adapter must match the same golden, which is
  how cross-provider parity is proven without one test importing every
  adapter.
- **Scripted streaming model** `--model scripted-stream`: the milestone 3
  scripted grammar wrapped in the streaming contract, plus the new forms of
  section 12. It streams answers in chunks of 8 characters, splits tool
  arguments into three fragments, and reports deterministic usage. It needs no
  network.
- **Test hooks**, inert unless the variable is set:
  - `HARNESS_TEST_EXIT_AFTER`: adds the points `modelOutputDelta`,
    `inputReceived`, `questionAsked`, `runPaused`, `compactionStarted` and
    `budgetReserved` to the milestone 2 and 3 points.
  - `HARNESS_TEST_STEP_DELAY_MS=<n>`: `scripted-stream` waits `n` ms between
    deltas, so a second client can act while a turn streams.
  - `HARNESS_TEST_MODEL_FAULT=<fault>@<attempt>[,...]`: makes
    `scripted-stream` fail the given global attempt number with `cutStream`,
    `cutToolArguments`, `invalidToolJson`, `rateLimit`, `retryAfterLong`,
    `contextOverflow`, `emptyResponse`, `summaryError` or `summaryInvalid`.
  - `HARNESS_TEST_CLOCK_OFFSET=<seconds>`: adds an offset to the wall clock
    used for deadlines and question expiry, so expiry tests do not sleep.
    Monotonic timers are not affected.

### 1.1 The first failing test, wire parity (W1)

`test/wire_<adapter>_test.dart` (one file per adapter, section 13.1) calls the
shared `runReadEditParity(codec, provider, env)`. For `openai` it runs twice,
with `--stream off` and `--stream on`. `S` is a store, `W` a fresh copy of the
workspace template, and `K` the fake key `sk-fixture-secret-4f2a`.

| Step | Command and input | Then |
| --- | --- | --- |
| W1.1 | Start the mock server with the codec and the read-and-edit script. `$H new --store S --workspace W` | Exit 0 |
| W1.2 | `$H send --store S --id X --model live --provider <p> --decision approve --request-id w1 --message 'replace draft with ready'` with `<PREFIX>_API_KEY=K` and `<PREFIX>_BASE_URL=http://127.0.0.1:<port>/<base path>` (section 3.1) | Exit 0. `note.txt` = `Status: ready\n` |
| W1.3 | Inspect `events.jsonl` | The projection equals the golden file exactly. There are four `modelRequested` and four `modelResponded` events, each with `attemptId`, `attempt: 1`, `provider.adapter`, `stopReason` and `usage{source: provider}`. When streaming, at least one `modelOutputDelta` precedes the final `modelResponded`, and the concatenated delta text of that attempt equals its `content` |
| W1.4 | Inspect the captured requests | Four requests to the adapter's endpoint path. Request 1 carries every tool of the run with the translated schema (section 3.7). Request 4 contains the three earlier tool calls, each followed by exactly its own result, in the provider's format, and the assistant preamble `I will search.` before the first call. No request contains text from an attempt that did not complete |
| W1.5 | Grep every file under `S`, stdout and stderr | `K` never appears. In captured requests, `K` appears only in the provider's credential header (`Authorization`, `x-api-key` or `x-goog-api-key`), never in a URL |
| W1.6 | Restart: `$H send ... --request-id w2 --message report` against the same mock server, now scripted to answer from the last `edit_file` result in the request | Exit 0. The request contains turn 1's calls and results unchanged and turn 1's answer as assistant text |
| W1.7 | `$H show` and `$H events --after 0` | Exit 0. `events` is byte-identical to `events.jsonl`. `show` renders the new event types by name |
| W1.8 | `$H context --store S --id X --provider <p>` | Exit 0. Prints the request estimate that the next model step would use (section 9.2), with no model call |

### 1.2 The first failing test, long task (L1)

`test/phase4_acceptance_test.dart` uses `--model scripted-stream`, so it runs
offline on every platform. Steps run in order against one store and one
workspace.

| Step | Command and input | Then |
| --- | --- | --- |
| L1.1 | `$H new --store S --workspace W` | Exit 0. Session `X` |
| L1.2 | P1: `$H send --store S --id X --model scripted-stream --show-deltas --decision approve --request-id l1 --message 'work 6 on note.txt'` with `HARNESS_TEST_STEP_DELAY_MS=150` | P1 prints ephemeral `{"type":"textDelta","ephemeral":true,...}` lines. The log has `modelOutputDelta` events, which are never on stdout as ephemeral lines |
| L1.3 | While P1 streams step 2: P2 runs `$H send --store S --id X --steer --request-id s1 --message 'focus on line 1'` | P2 exits 0 with `Steer accepted as input <i> for turn <t>`. The log has `inputReceived{kind: steer}` at once, then `inputApplied{boundary.kind: beforeModelRequest}` after the `toolFinished` of step 2 and before the next `modelRequested`. The next request's view ends with `[assistant calls][tool results][user: focus on line 1]` |
| L1.4 | While P1 still runs: P3 `$H send ... --queue --request-id q1 --message 'ask Proceed? options yes\|no'` | P3 exits 0 with `Queued request q1 as input <j>`. P1's turn `t` ends `runFinished{completed, answer: 'Worked 6 steps; steered: focus on line 1'}`. Then P1 records `runStarted{requestId: q1, inputId: j, origin: {kind: user, client: cli}, kind: queue}` as turn `t2` |
| L1.5 | P1 was started with stdin closed, so the question cannot be prompted | Turn `t2` records `questionAsked{questionId: Q, options: [yes, no]}`, then `runPaused{reason: awaitingAnswer, checkpoint.next.kind: question}`. P1 releases the lock and exits 8 |
| L1.6 | `$H questions --store S --id X` and `$H list --store S` | One JSON line with `questionId: Q`, the prompt, options and `status: pending`. `list` shows `status: paused, pauseReason: awaitingAnswer` |
| L1.7 | `$H answer --store S --id X --question Q --choice yes --request-id a1` | Exit 0. `questionAnswered{responder: {kind: user, client: cli}}`. No model call |
| L1.8 | `$H resume --store S --id X --model scripted-stream --request-id r1` | Exit 0. `runResumed{runId: t2}`, then `toolFinished{result: {status: answered, choiceIds: [yes]}}`, and the answer `Answer: yes` |
| L1.9 | `$H send ... --tier semi_auto --token-budget <B> --request-id l2 --message 'append 4 to log.txt'`, where the test computes `B` from the deterministic `scripted-stream` usage so that the third reservation does not fit | Exit 7. `constraintsDeclared{tokenBudget: <B>}`. Two `edit_file` calls finished `ok`, then `runPaused{reason: tokenBudget, usage, remaining, checkpoint}`. `log.txt` holds exactly two lines |
| L1.10 | `$H resume ... --add-tokens 20000 --request-id r2` | Exit 0. `budgetExtended`, `runResumed`. `log.txt` holds exactly `line 1` to `line 4`, once each. Each `edit_file` call id has exactly one `toolStarted` |
| L1.11 | Create `big.txt`. `$H send ... --context-window 16000 --max-output-tokens 2000 --request-id l3 --message 'bulk big.txt 30'` | Exit 0. At least one `contextReduced{stage: elide}`, then `compactionStarted`, `modelRequested{purpose: compaction}`, `compactionCommitted{fromSequence: 1, toSequence: n}`. No request exceeds the usable window (section 5.2) |
| L1.12 | `$H send ... --context-window 16000 --max-output-tokens 2000 --request-id l4 --message 'recall focus on line 1'` | Exit 0. The model calls `history_search {query: 'focus on line 1'}`. The result cites the sequence of the L1.3 `inputReceived`, which is inside the compacted range. The answer is `Found at sequence <s>` |
| L1.13 | `$H compaction list` and `$H compaction show --compaction <c>` | Exit 0. The range, method, pinned user messages (L1.2 to L1.4 and L1.9 messages verbatim), task state and summary |
| L1.14 | P1: `$H send ... --request-id l5 --message 'work 50 on note.txt'` with a step delay. P2: `$H cancel` while a delta of step 3 is streaming | P1 exits 3. `modelAttemptAborted{reason: cancelled, partial.textChars > 0}` is the last record for that attempt, and no `modelResponded` exists for it. A later `send report` request contains none of the aborted text |
| L1.15 | `$H show` and `$H events --after 0` | Exit 0. `events` is byte-identical to `events.jsonl`. Sequences are gapless |

### 1.3 Streaming contract

Library rows use `test/support/fake_client.dart`, a `ModelClient` that replays
a list of `ModelStreamEvent` values. Wire rows use the mock server.

| ID | Case | Then |
| --- | --- | --- |
| S1 Delta versus answer | Text streamed in 5 deltas, then completed with `endTurn` | `modelResponded{kind: answer, text}` where `text` is the concatenation. `runFinished.answer` equals it. The deltas are in `modelOutputDelta` (coalesced, section 2.8) and are never in any request |
| S2 Cut during text | The stream closes after 2 text deltas, with no terminal event | `modelAttemptFailed{error.kind: truncatedStream, retryable: true, partial.textChars, disposition: retry}`. Attempt 2 has a new `attemptId` and `attempt: 2`. Its request body is byte-identical to attempt 1's. The answer comes only from attempt 2 |
| S3 Cut inside tool arguments | A tool call starts, one argument fragment arrives, then the stream closes | No `toolProposed`. Retry as in S2. If all 4 attempts are cut: `runPaused{reason: providerUnavailable}`, exit 7, no `toolProposed` anywhere, and the workspace is unchanged |
| S4 Invalid JSON in a completed reply | The stream completes with `toolUse`, but the assembled arguments are `{"path": "note.txt"` | `toolProposed{arguments: {}, argumentsError: {code: invalidJson, raw: <at most 2048 chars>}}`, then `toolFinished{result: {status: rejected, reason: invalidArguments, detail: 'Arguments are not valid JSON'}}`. No policy prompt and no `toolStarted`. The next request carries the call and this result, so the model can correct itself |
| S5 Arguments not an object | Assembled arguments `[1]` or `"x"` | As S4 with `code: notAnObject` and `detail: 'Arguments must be a JSON object'` |
| S6 Schema mismatch | A missing required property, a wrong type, or a value outside `enum` or bounds | `toolFinished{result: {status: rejected, reason: invalidArguments, errors: [{path, message}]}}` before any policy event. (The legacy path keeps its milestone 3 behavior, rule R6) |
| S7 Unknown tool | A call to a name that is not in the tool set | `{status: unavailable}`, as in milestone 1 |
| S8 Retryable status | HTTP 429 with `Retry-After: 1`, then success. Separately 500, 502, 503, 504, Anthropic 529, an Anthropic `overloaded_error` event mid-stream, and Gemini `UNAVAILABLE` | `modelAttemptFailed{error.kind: rateLimited \| overloaded \| transient, retryAfterMs?, disposition: retry, delayMs}`. The retry waits at least `Retry-After` on the monotonic clock |
| S9 Long Retry-After | `Retry-After: 120` | No waiting. `modelAttemptFailed{disposition: pause}`, then `runPaused{reason: providerUnavailable, detail: {retryAfterMs: 120000}}`. Exit 7 |
| S10 Fatal errors | 400 invalid request, 401, 403, 404 (unknown model), 429 with OpenAI `insufficient_quota` | No retry. `modelAttemptFailed{disposition: fail, error.kind: invalidRequest \| authentication \| permission \| notFound \| quotaExhausted}`, then `runFinished{status: failed, reason}`. Exit 1. The key appears nowhere |
| S11 Cancel while streaming | `cancel` from P2 during deltas | The HTTP connection is closed within 1 s (the mock server observes the close). `modelAttemptAborted{reason: cancelled, partial}`. `runFinished{status: cancelled}`. Exit 3 |
| S12 Output limit | The stop reason is `maxOutputTokens`, with text and a half-received tool call | `modelResponded{kind: incomplete, stopReason: maxOutputTokens, discardedCalls: 1}`. No `toolProposed`. `runFinished{status: incomplete, reason: 'Provider stopped: maxOutputTokens'}`. Exit 1 |
| S13 Content filter or refusal | The stop reason is `contentFilter` or `refusal` | `kind: incomplete` with that reason. Not retried |
| S14 Empty reply | Completed with `endTurn`, no text and no calls | One retry with `error.kind: emptyResponse`. If it repeats, `runFinished{status: incomplete, reason: emptyResponse}` |
| S15 Idle stream | No bytes for longer than `--stream-idle-timeout 2s` | The attempt is aborted with `error.kind: stalled, retryable: true` and retried |
| S16 Contract violations | Adapter unit tests feed events after the terminal event, a delta for an index that was never started, a duplicate start for one index, or two terminal events | `ModelError(kind: protocol)`, retried once, then `failed`. Nothing is proposed |
| S17 Preamble and calls | Text followed by two tool calls in one reply | `modelResponded{kind: call, content: <text>, calls: [2 entries]}`. The calls run in index order. The text is assistant preamble in later requests, never an answer |
| S18 Provider request id | The provider returns a request id header (`x-request-id`, `request-id`) or field | Stored as `providerRequestId` on `modelResponded` and `modelAttemptFailed`, for support cases |

### 1.4 Provider adapters

Each row runs for every adapter in its own wire test file, unless a row names
one adapter. Section 3 holds the mapping tables that these rows assert.

| ID | Case | Then |
| --- | --- | --- |
| P1 Golden requests | The W1 run | Request 4 equals `test/fixtures/phase4/requests/<adapter>.json` after the version hash is replaced by `<version>` |
| P2 Tool schemas | Every tool of the milestone 4 CLI tool set | The translated tool definitions equal `test/fixtures/phase4/tools/<adapter>.json`. The Gemini translation reports the removed keywords (section 3.7) |
| P3 Stop reasons | Every row of table 3.9 | The neutral `stopReason`, `rawStopReason` and reply kind |
| P4 Errors | Every row of table 3.8 | The neutral error kind, `retryable` and disposition |
| P5 Usage | Every row of table 3.10 | Normalized usage. Missing fields are `null`, never 0 |
| P6 Continuation | Responses with a reasoning item, Anthropic with a thinking block (`ANTHROPIC_THINKING_BUDGET=1024`), Gemini with a `thoughtSignature` | The blob is written to `<session>/continuations/<attemptId>.json` before `modelResponded` (which records `continuation: {adapter, sha256, bytes}`). The next request of the same adapter replays it in the provider's format. A request of another adapter does not, and its `modelRequested.continuations` is `{used: 0, dropped: 1}` |
| P7 Credentials | The fake key `K` | As W1.5. A Gemini key is sent only as the `x-goog-api-key` header, never as `?key=` |
| P8 Endpoint validation | `<PREFIX>_BASE_URL` with `http` on a non-loopback host, user info, a query, or a fragment | Exit 1 with the milestone 1 message pattern naming the variable. No event is appended |
| P9 Missing key | `--provider anthropic` without `ANTHROPIC_API_KEY` | Exit 1 with `Set ANTHROPIC_API_KEY for live mode`, before any event (as for OpenAI) |
| P10 Stream equivalence | The W1 run with `--stream off` | The same projection and file outcome as `--stream on`, with no `modelOutputDelta` events |
| P11 Chat legacy identity (`openai`) | Library: the same `Transcript` history encoded by `OpenAiModel` and by `OpenAiChatClient(stream: false)` | The request bodies are byte-identical, including `parallel_tool_calls: false` and the absence of `max_tokens`, `stream` and `stream_options` |
| P12 Message merging (`anthropic`, `gemini`) | Tool results followed by a steer in the view | One user message (Anthropic) or one `user` content (Gemini) with the tool results first and the steer text last |
| P13 Gemini call ids (`gemini`) | `functionCall` parts without `id` | Synthesized provider ids `gemini:<attemptId>:<index>`. `functionResponse` parts are sent in the same order with the same `name` and no `id` |
| P14 Responses statelessness (`openai-responses`) | Every request | `store: false`, no `previous_response_id`, and `include: ["reasoning.encrypted_content"]` |
| P15 Gateway without Responses (`openai-responses`) | The base URL answers `/responses` with 404 or 405 | `error.kind: notFound`, exit 1, with the message `The endpoint does not implement the Responses API; use --provider openai` |

### 1.5 Inputs: steer, queue and host context

| ID | Case | Then |
| --- | --- | --- |
| I1 Steer at a boundary | L1.3 | As specified there |
| I2 Steer never splits a pair | P1 holds before the execution check of a `run_command` (milestone 3 `HARNESS_TEST_HOLD_BEFORE=execution`). P2 steers, then the test releases the hold | `inputReceived` is durable while the call is held. `inputApplied` comes after the `toolFinished` of **every** call of that reply and before the next `modelRequested` |
| I3 Interrupting steer | P2 runs `send --steer --interrupt` while P1 streams | `modelAttemptAborted{reason: superseded, inputId}`, then `inputApplied`, then a new attempt whose request ends with the steer. The partial text appears in no request. If a tool is running, the interrupt waits for its `toolFinished`, and the unstarted calls of that reply get `toolFinished{result: {status: skipped, reason: steered}}` |
| I4 Steer while idle | No active turn | Exit 1 with `No active turn to steer; use send`. Nothing is appended |
| I5 Steer at completion | The steer is received while the attempt that produces the final answer streams | The turn completes with that answer. The steer is promoted: `inputApplied{boundary: {kind: promotedToTurn, runId: t2}}`, then `runStarted{inputId, kind: steer}` for `t2`, before any queued input |
| I6 Steer and cancel | A pending steer, then `cancel` | `inputDiscarded{reason: cancelled}` before `runFinished{cancelled}` |
| I7 Queue order | Two `send --queue` while active | Two turns in the order of their `inputReceived`, after the active turn completes. `send --queue --wait` follows the log and exits with the code of its own turn |
| I8 Queue after a failed turn | The active turn ends `failed`, `cancelled`, `incomplete` or `interrupted` | Each pending queued input gets `inputDiscarded{reason: precedingTurn<Status>}`. `inputs list --all` shows them, so the user can send them again |
| I9 Queue while paused | A paused turn, then `send --queue` | The client takes the lock, records `inputReceived{kind: queue}` and exits 0. The input runs after the resumed turn completes |
| I10 Queue while idle | No active or paused turn | A normal `send`. No `inputReceived` event |
| I11 Host context | `inject --source ide --text '<selection>'` while active, once with `--visibility model` and once with `--visibility host` | The model-visible input is applied at the next boundary in the envelope of section 4.3. The host-only input is recorded and never appears in a request or in `history_search`. While idle, a model-visible context input waits and is applied at the start of the next turn, right before the user message |
| I12 Dedup | The same `--request-id` twice for `--steer`, `--queue`, `inject` or `answer` | One `inputReceived`. The second call prints the existing record and exits 0. The same id with different text exits 1 with `Request id r was used for different input` |
| I13 Withdrawn input | P1 cannot consume control files for 10 s (a test holds it inside a long synchronous tool) | The client withdraws its file (section 4.4) and exits 6 with `Session busy; input not accepted`. The holder never records it |
| I14 Size limit | Text larger than 64 KiB for `--steer`, `--queue` or `inject` | Exit 1 with `Input too large (limit 65536 bytes)`. Nothing is written |
| I15 Library parity | `InputQueue` used in-process | The same events and boundaries as I1 to I11 |

### 1.6 Questions (`ask_user`)

| ID | Case | Then |
| --- | --- | --- |
| Q1 Interactive answer | `send --model scripted-stream --message 'ask Proceed? options yes\|no'` with stdin open. The test writes `1` | The prompt block of section 4.6 is printed. `questionAsked`, then `questionAnswered{responder: {kind: user, client: cli-prompt}}`, then `toolFinished{result: {status: answered, choiceIds: [yes]}}`. Answer `Answer: yes` |
| Q2 Pause when no one can answer | Stdin at end of input, or `--on-question pause` | `runPaused{reason: awaitingAnswer}`. Exit 8. The lock is released |
| Q3 Inspect | L1.6 | As specified there |
| Q4 Second client while waiting | P1 waits at the prompt. P2 runs `answer --choice no` | P2 exits 0 with `Answer accepted for question Q`. P1 records `questionAnswered{responder: {kind: user, client: cli}}`, prints `Answered by another client`, and stops reading for that question |
| Q5 Answer then resume | L1.7 and L1.8 | As specified there |
| Q6 Answer and resume together | `answer --resume --model scripted-stream` | The same events as Q5, in one process |
| Q7 Invalid answers | An unknown choice id, two choices without `multiSelect`, free text when `allowFreeText` is false, or an empty answer | Exit 1 with `Unknown option`, `Choose one option`, `Free text not allowed` or `Empty answer`. Nothing is written |
| Q8 Expiry while paused | `ask ... timeout 60` paused. Then `HARNESS_TEST_CLOCK_OFFSET=120 answer ...` | Exit 1 with `Question Q expired at <time>`. The client takes the lock and records `questionClosed{reason: expired}`. A later `resume` delivers `{status: expired}` to the model |
| Q9 Expiry while waiting | P1 at the prompt, the question expires | `questionClosed{reason: expired}`, `toolFinished{result: {status: expired}}`, and the loop continues |
| Q10 Late answer after cancel | A paused question, then `cancel`, then `answer` | `cancel` takes the lock and records `cancelRequested`, `questionClosed{reason: cancelled}`, `toolFinished{result: {status: cancelled}}` and `runFinished{status: cancelled}`. The later `answer` exits 1 with `Question Q is closed: cancelled` and appends nothing |
| Q11 Answer and cancel race | Both while P1 waits | Exactly one of `questionAnswered` and `questionClosed{cancelled}` is durable for Q. The losing client reports the winner and exits 1 if it was the answer |
| Q12 Duplicate answer | The same request id twice, then a different request id | The first is idempotent (exit 0). The second exits 1 with `Question Q is already answered` |
| Q13 Decline | `answer --decline` | `toolFinished{result: {status: declined}}` |
| Q14 Crash while waiting | `HARNESS_TEST_EXIT_AFTER=questionAsked` with an interactive prompt | The next `send` appends `questionClosed{reason: interrupted, recovered: true}` and the milestone 2 recovery records. Only an explicit `runPaused` makes a turn resumable |
| Q15 Disabled tool | `--disable-tool ask_user`, or a deny rule for `ask_user` | Not in the request tool list when disabled. With a deny rule the call is denied by policy, as in milestone 3 |
| Q16 Policy class | `ask_user` in every tier | `policyEvaluated{verdict: allow, deciding.code: tierDefault}` (it is a `read` tool). No approval prompt |

### 1.7 Context window, compaction and `history_search`

| ID | Case | Then |
| --- | --- | --- |
| CX1 Estimate | Any streaming request | `modelRequested.estimate = {method, calibration, window, outputReserve, margin, usable, instructions, tools, messages, toolResults, total}` (section 5.1) |
| CX2 Fits | `total <= usable` | No `contextReduced` and no compaction |
| CX3 Elide first | `bulk big.txt 6` with `--context-window 30000` | `contextReduced{stage: elide, toolCallIds, thresholdBytes, before, after}`. The stubs follow section 5.4. The newest step's result, which alone exceeds 25% of `usable`, keeps an 8192-byte head. Each call keeps its pair |
| CX4 Elided content is retrievable | `history_search {ref: {sequence: s}}` for an elided result | Pages whose concatenation is byte-identical to the original `toolFinished.result` JSON |
| CX5 Compact second | Elision is not enough (L1.11) | The records of section 5.5 in order. The next request is `[summary][preserved user messages][protected tail]`. A pair validator (section 5.3) passes on every request |
| CX6 Constraints preserved | Turn 1's message is `Never modify check.dart. work 3 on note.txt` | After compaction, that text appears verbatim in the preserved user messages of every later request |
| CX7 Summary failure | `HARNESS_TEST_MODEL_FAULT=summaryInvalid@*` or `summaryError@*` | `compactionFailed{reason: invalidSummary \| modelError, fallback: mechanical}`, then `compactionCommitted{method: mechanical}`. The turn continues. `events.jsonl` keeps every original line |
| CX8 Still too large | The protected tail alone exceeds the usable window | `runPaused{reason: contextOverflow, detail: {usable, required, largest}}`. Exit 7. `context` explains it. `resume --context-window <larger>` or `resume --provider <other>` continues |
| CX9 Provider overflow | The provider returns its context overflow error (table 3.8) | One forced reduction (elide, then compact) and one retry. The estimator calibration rises (section 5.1). A second overflow pauses as CX8 |
| CX10 Search | `recall <phrase>` | Matches are literal and case-insensitive over model-visible content only, including compacted text. Results never include host-only inputs, continuation blobs, policy or approval records, or another session's content |
| CX11 Search limits | `limit` above 100, a negative `offset`, an unknown `ref` | `rejected` with `invalidArguments` or `unknownRef` |
| CX12 Cancel during compaction | `cancel` while the summary attempt streams | `modelAttemptAborted{reason: cancelled}`, `compactionFailed{reason: cancelled}`, `runFinished{status: cancelled}`. No commit |
| CX13 Crash during compaction | `HARNESS_TEST_EXIT_AFTER=compactionStarted` | The next lock holder appends `compactionFailed{reason: interrupted, recovered: true}`. The model view is unchanged |
| CX14 Deterministic requests | Rebuild the next request from the log in a new process | Byte-identical to the request that the original process would send (golden) |
| CX15 Repeated compaction | Enough steps for two compactions | The second covers `1..n2` with `n2 > n1`. Its summary request includes the first summary. The view uses only the latest commit |
| CX16 Compaction costs | Any compaction | Its attempts carry `purpose: compaction` and count toward the token and cost budgets |

### 1.8 Usage, budgets, pause and resume

| ID | Case | Then |
| --- | --- | --- |
| U1 No default cap | `work 60 on note.txt` without constraints | Exit 0 after 61 model steps. No `constraintsDeclared` and no ledger events |
| U2 `maxTurns` unchanged | Library `Run(maxTurns: 2)` on the streaming path | `runFinished{status: incomplete, reason: 'Turn limit reached'}`, as in milestone 1 |
| U3 Usage | Any run | Each `modelResponded`, `modelAttemptFailed` and `modelAttemptAborted` carries `usage`. `usage --store S --id X` prints totals per turn, purpose and adapter, with `source` and `bound` labels |
| U4 Pause before a request | The token reservation for the next step does not fit | `budgetReserved` is not written. `runPaused{reason: tokenBudget, checkpoint.next.kind: modelRequest}`. No `modelRequested` follows. Exit 7 |
| U5 Pause before calls | The settled usage of a reply with calls exhausts the budget | `runPaused{checkpoint.next: {kind: toolCalls, toolCallIds}}` at boundary B2. On resume these calls start at the proposal phase with fresh policy evaluation, and each runs exactly once |
| U6 Top-up | L1.10 | As specified there |
| U7 Not enough | `resume --add-tokens 10` | Exit 7 with `Still paused: tokenBudget needs at least <n> more tokens`. Nothing is appended |
| U8 Cost budget | `--cost-budget 0.05 --price-table F` | Each reservation and settlement carries `cost{micros, currency, bound: estimate, basis: hostPriceTable}`. A missing price for the active model exits 1 with `No price for <family>/<model> in --price-table` before `runStarted` |
| U9 Deadline | `--time-limit 2s` with a step delay | The streaming attempt is aborted at the deadline (`modelAttemptAborted{reason: deadline}`). `runPaused{reason: deadline}`. A `run_command` started before the deadline records `effectiveTimeoutMs = min(timeoutMs, remaining)` in `toolStarted` |
| U10 Deadline during a write | The deadline passes while an approved `edit_file` is held before its effect | The write completes and `toolFinished{ok}` is recorded. The pause happens at the next boundary. On resume there is no second `toolStarted` for that call |
| U11 Stall | `repeat` with `--stall-repeat 3` | After the third identical call fingerprint with an identical result: `runPaused{reason: stall, detail: {fingerprint, count: 3}}`. Resume resets the counter |
| U12 Ledger | Any budgeted step | `budgetReserved{reservationId, tokens, bound}` before `modelRequested`, then `budgetSettled{reservationId, actual, overrun}` or `budgetReleased{reason}`. Overruns are reported, never hidden |
| U13 Session scope | `budget set --store S --id X --tokens 50000` | `constraintsDeclared{scope: session}`. It applies to every later turn. The tighter of the turn and session limits decides |
| U14 Pause and jobs | A background job runs when the turn pauses | `jobFinished{status: turnPaused}` before `runPaused`, as milestone 3 does for `turnEnded` |
| U15 Cancel a paused turn | `cancel` on a paused turn | The client takes the lock and records `cancelRequested` and `runFinished{status: cancelled}`. Pending queued inputs are discarded |
| U16 Send while paused | `send` (without `--queue`) | Exit 7 (`Turn t is paused (<reason>); resume or cancel it`) or exit 8 for `awaitingAnswer`. Nothing is appended |
| U17 Crash with a reservation | `HARNESS_TEST_EXIT_AFTER=budgetReserved` | The next lock holder appends `budgetSettled{actual: <the full reservation>, bound: estimate, recovered: true}` |
| U18 Resume on another provider | A turn paused under `anthropic`, resumed with `--provider gemini` | Allowed. The continuation blob is dropped and recorded (P6). `runResumed.provider` names the new adapter |
| U19 Resume dedup | `resume` twice with the same request id | The second prints the existing `runResumed` and exits with the current turn code, or 6 while it is active |

### 1.9 Compatibility

| ID | Given | Then |
| --- | --- | --- |
| E1 | `example/demo.dart` | Byte-identical. `test/demo_test.dart` passes unmodified |
| E2 | Every milestone 1 to 3 test file | Passes unmodified (`git diff main -- test/` shows only added files) |
| E3 | `--model scripted` | The event sequence of every milestone 2 and 3 scenario is identical: no `attemptId`, `usage`, deltas or ledger events. `configSnapshot.tools` gains `ask_user` and `history_search` entries, which is additive. Tools are listed in milestone 3 order, then `ask_user`, then `history_search` |
| E4 | Library `Run(model: ...)` | Identical events to milestone 3 (rule R6) |
| E5 | `OpenAiModel` | Same constructor, `environment` factory, `call` signature and request bodies. `test/provider_test.dart` is unmodified |
| E6 | A milestone 1, 2 or 3 log continued with a streaming adapter | `ConversationView` of the legacy events produces the same messages as `Transcript.modelHistory()` (asserted through P11 byte identity), and the new turn appends additive events only |
| E7 | `--model live --provider openai` | Defaults to `--stream off`, and the request body is byte-identical to milestone 3 for the same history (P11) |
| E8 | `demo.dart replay` on a milestone 4 session | Exit 0. New event types print by name |
| E9 | Policy | Tiers, rules, grants, `policy simulate` and `policy explain` are unchanged. The new tools are `read` tools and appear in the matrix as such |

### 1.10 Exit codes

Codes 0 to 6 and 99 keep their meanings: completed, error or rejected,
denied, cancelled, conflict, blocked by an unresolved effect, busy, and the
test hook. Two codes are new:

- **7**: the turn is paused by a constraint (`tokenBudget`, `costBudget`,
  `deadline`, `stall`), by `contextOverflow` or by `providerUnavailable`.
- **8**: the turn is paused awaiting an answer to a question.

A process that runs several turns (its own, then drained queued inputs) exits
with the code of the **last** turn it ran, and prints
`Turn <t> finished: <status> (code <n>)` after each turn.

`resume` exits with the resulting turn code. `answer`, `questions`, `inject`,
`inputs`, `usage`, `budget`, `compaction`, `context` and `providers` exit 0 on
success and 1 on error.

## 2. Streaming model contract

### 2.1 Attempt lifecycle

```
model step (streaming path)
  boundary B1: apply pending inputs -> check deadline -> plan context (elide | compact | overflow)
            -> reserve budget (if any)                         [budgetReserved]
  modelRequested{attemptId, attempt, purpose, provider, estimate, reservationId?}
  client.stream(request) -> ResponseAssembler (+ modelOutputDelta, coalesced)
  terminal:
    AttemptCompleted, valid     -> modelResponded{...}           -> budgetSettled
    AttemptFailed, retryable    -> modelAttemptFailed{retry}     -> budgetSettled (estimated) -> wait -> next attempt
    AttemptFailed, fatal        -> modelAttemptFailed{fail}      -> budgetSettled -> runFinished{failed}
    retries exhausted, or a long Retry-After
                                -> modelAttemptFailed{pause}     -> budgetSettled -> runPaused{providerUnavailable}
    cancel | deadline | steer interrupt | idle stall
                                -> modelAttemptAborted{reason}   -> budgetSettled (estimated)
  reply kind:
    answer     -> runFinished{completed, answer}  (or promote a pending steer, I5)
    call       -> for each call: boundary B2 -> milestone 3 per-call loop
    incomplete -> runFinished{incomplete, reason}
```

Each retry is a **new attempt**: a new `attemptId`, a new `modelRequested`, a
fresh context plan and a fresh reservation. Output from a failed or aborted
attempt is never stitched into a later attempt.

### 2.2 Assembly rules

`ResponseAssembler` (section 8.1) is core code shared by every adapter. Adapters
only translate wire events into `ModelStreamEvent` values. The assembler
enforces these rules. A violation raises `ModelError(kind: protocol)`.

1. An attempt yields exactly one terminal event: `AttemptCompleted` or
   `AttemptFailed`. Any event after it is a violation. A stream that ends
   without a terminal event is `truncatedStream`.
2. `ToolCallStarted(index)` happens at most once per index. `ToolCallDelta`
   and `ToolCallFinished` for an index that was never started are violations.
3. At `AttemptCompleted`, every started call must be finished. An unfinished
   call is a violation, because the arguments may be incomplete.
4. Argument fragments are concatenated in arrival order and decoded once, at
   `AttemptCompleted`. An empty string decodes as `{}`. A decoding failure or a
   non-object value is recorded as `argumentsError` on that call (S4, S5): the
   reply still completes, but that call is rejected without execution.
5. When the stop reason is `maxOutputTokens`, every call is discarded
   (`discardedCalls`), even if its JSON parses, because the provider may have
   stopped inside it.
6. Tool names must be non-empty. Unknown names stay as they are, and the run
   loop answers them with `unavailable`.
7. Runtime tool call ids come from `newId()` and are assigned at assembly, in
   index order, as in milestone 1. Provider call ids are kept as
   `providerId`. A missing provider id is synthesized as
   `<adapter>:<attemptId>:<index>`.
8. Validation against the neutral schema (section 3.7) runs in the run loop,
   after `toolProposed` and before any policy event (S6).

### 2.3 Reply kinds

| Neutral stop reason | Calls present | Reply kind | Run effect |
| --- | --- | --- | --- |
| `endTurn` | No, text present | `answer` | `runFinished{completed}` |
| `endTurn` | No, no text | — | `emptyResponse`, retried once (S14), then `incomplete` |
| `toolUse` or `endTurn` | Yes | `call` | Execute the calls |
| `maxOutputTokens` | Any | `incomplete` | Calls discarded |
| `contentFilter`, `refusal` | Any | `incomplete` | Not retried |
| `contextWindowExceeded` | Any | — | Handled as the error `contextOverflow` (CX9) |
| `malformedToolCall` | Any | — | Retryable error `protocol`, retried once |
| `other` | Any | `incomplete` | `reason` carries `rawStopReason` |

Some providers report `endTurn` (Gemini `STOP`) when the reply contains calls,
so the presence of complete calls decides between `answer` and `call`.

### 2.4 Error taxonomy

| Kind | Retryable | Typical sources | Disposition when retries run out |
| --- | --- | --- | --- |
| `rateLimited` | Yes, honoring `Retry-After` | HTTP 429 | Pause (`providerUnavailable`) |
| `overloaded` | Yes | HTTP 529, Anthropic `overloaded_error`, Gemini `UNAVAILABLE` | Pause |
| `transient` | Yes | HTTP 500, 502, 503, 504, connection reset, TLS failure, DNS failure | Pause |
| `timeout` | Yes | Connect timeout (30 s), first-byte timeout (120 s) | Pause |
| `stalled` | Yes | No bytes within `--stream-idle-timeout` (default 120 s) | Pause |
| `truncatedStream` | Yes | EOF without a terminal marker | Pause |
| `protocol` | Once | Assembly violations, unparseable SSE or JSON, `malformedToolCall` | Fail |
| `emptyResponse` | Once | S14 | `incomplete` |
| `contextOverflow` | Once, after a forced reduction | Table 3.8 | Pause (`contextOverflow`) |
| `invalidRequest` | No | HTTP 400, 422 | Fail |
| `authentication` | No | HTTP 401 | Fail |
| `permission` | No | HTTP 403 | Fail |
| `notFound` | No | HTTP 404, 405 | Fail |
| `quotaExhausted` | No | HTTP 429 with OpenAI `insufficient_quota`, Gemini `RESOURCE_EXHAUSTED` with a quota-failure detail of type daily or project limit | Fail |
| `contentFiltered` | No | Gemini `promptFeedback.blockReason` | `incomplete` |
| `cancelled` | — | The cancellation token | `modelAttemptAborted`, not an error |

`ModelError.message` is at most 500 characters, taken from the provider's error
message. Credential values and request bodies are never included.

### 2.5 Retry policy

- At most 4 attempts per model step (the first plus 3 retries). `protocol`,
  `emptyResponse` and `contextOverflow` allow one retry each.
- The delay before retry `n` (1-based) is a uniformly random value in
  `[0, min(30 s, 1 s * 2^(n-1))]` (full jitter). Tests inject a seeded `Random`.
- `Retry-After` (seconds or an HTTP date) and Anthropic's or OpenAI's reset
  headers set a lower bound for the delay. A value above 60 s is not waited
  for: the step pauses with `providerUnavailable` (S9).
- Before each retry the loop checks cancellation, the deadline and the budget,
  and plans the context again. A pending interrupting steer replaces the
  retry with a new step.
- The legacy path keeps its milestone 1 behavior: any exception ends the run as
  `failed`.

### 2.6 Usage

Neutral `Usage` fields: `inputTokens` (every prompt token, including cached
ones), `outputTokens` (including reasoning), `cachedInputTokens`,
`cacheWriteTokens`, `reasoningTokens`, `source` (`provider` or `estimated`)
and `partial` (true for a failed or aborted attempt). A field the provider did
not report is `null`. Section 3.10 maps each provider.

For a failed or aborted attempt the provider usually reports nothing. Usage is
then estimated: input from the request estimate (section 5.1) and output as
`ceil(utf8 bytes of received text and argument fragments / 3)`, with
`source: estimated`. If the provider reported input usage early (Anthropic
`message_start`), that number is used and labeled `provider`.

### 2.7 Continuations

- An adapter may return a `Continuation{adapter, format, data}` with
  `AttemptCompleted`. The core treats `data` as an opaque JSON value.
- The core writes it to `<session>/continuations/<attemptId>.json` (temporary
  file, flush, rename) **before** appending `modelResponded`, which records only
  `continuation: {adapter, format, sha256, bytes}`. Library hosts use
  `MemoryContinuationStore`. The session log never contains provider fields.
- When the core builds a request, it attaches a continuation to an assistant
  message only if its `adapter` equals the requesting client's adapter id and
  its SHA-256 matches. Otherwise the continuation is dropped and counted in
  `modelRequested.continuations: {used, dropped, missing}`.
- Each adapter defines its behavior without a continuation (section 3). It must
  never fail because a continuation is missing.
- A blob larger than 1 MiB is not stored. `modelResponded.continuation` then
  records `{adapter, dropped: tooLarge, bytes}`.
- Compaction drops the continuations of covered messages, because those
  messages are no longer sent.
- Continuations must not contain credentials. An adapter test asserts that the
  fake key does not occur in any stored blob.

### 2.8 Delta logging

- Text deltas are coalesced per attempt into `modelOutputDelta{attemptId,
  index, text, toolCalls?}` events. A coalesced event is flushed when 250 ms
  have passed since the previous flush, when 4096 characters are buffered, and
  always before the attempt's terminal record.
- `toolCalls` reports progress only: `[{index, name, argumentBytes}]`. Raw
  argument fragments are not logged, because they are not evidence until
  assembled.
- `index` counts the delta events of the attempt, starting at 0, so readers can
  detect gaps.
- `--delta-log off` disables these events. The default is `coalesced` on the
  streaming path. The legacy path never emits them.
- `--show-deltas` prints every raw delta as an ephemeral JSON line
  `{"type":"textDelta","ephemeral":true,"attemptId":...,"text":...}` on stdout.
  Ephemeral lines are not stored, and `events` never prints them.

### 2.9 Building a request

`ConversationView.fold(events)` (section 8.5) turns committed events into
neutral messages:

| Source event | Neutral message |
| --- | --- |
| `runStarted.message` | `user` text, origin `user` |
| `inputApplied` of a model-visible steer | `user` text, origin `steer`, at the boundary position |
| `inputApplied` of a model-visible context input | `user` text in the envelope of section 4.3 |
| `modelResponded{purpose: turn, kind: call}` | `assistant`: the `content` text (if any), then one `ToolUseBlock` per call that has a `toolProposed` event |
| `toolFinished` / `toolReconciled` | `tool`: one `ToolResultBlock`, in call order. Elided results use the stub of section 5.4 |
| `modelResponded{kind: answer}` | `assistant` text |
| Legacy logs without `modelResponded.calls` | The milestone 2 `modelHistory` grouping of `toolProposed` events. Answers come from `runFinished.answer` |
| `compactionCommitted` (latest) | Replaces sequences `1..toSequence` with the summary and preserved user messages (section 5.5) |

Excluded: deltas, failed and aborted attempts, `purpose: compaction` replies,
host-only inputs, policy and approval records, diffs, job progress, and
continuation blobs (which are attached separately as described in 2.7).

A call of a completed reply without `toolProposed` (a crash, or a call never
reached because of an interrupting steer) is omitted together with its result,
so no pair is ever half present. The pair validator (section 5.3) runs on every
request before the adapter encodes it. A failure is a bug: the run fails with
`protocol` and is not retried.

## 3. Provider adapters

### 3.1 Shared rules

| Provider name | Adapter id | Key | Base URL variable and default | Model variable and default | Endpoint |
| --- | --- | --- | --- | --- | --- |
| `openai` | `openai-chat` | `OPENAI_API_KEY` | `OPENAI_BASE_URL`, `https://api.openai.com/v1` | `OPENAI_MODEL`, `gpt-4.1-mini` (unchanged) | `{base}/chat/completions` |
| `openai-responses` | `openai-responses` | `OPENAI_API_KEY` | `OPENAI_BASE_URL`, same | `OPENAI_MODEL`, same | `{base}/responses` |
| `anthropic` | `anthropic` | `ANTHROPIC_API_KEY` | `ANTHROPIC_BASE_URL`, `https://api.anthropic.com` | `ANTHROPIC_MODEL`, `claude-sonnet-5-5` (**Open**, section 15) | `{base}/v1/messages` |
| `gemini` | `gemini` | `GEMINI_API_KEY` | `GEMINI_BASE_URL`, `https://generativelanguage.googleapis.com/v1beta` | `GEMINI_MODEL`, `gemini-2.5-flash` (**Open**) | `{base}/models/{model}:generateContent`, or `:streamGenerateContent?alt=sse` |

- **Base URLs** follow the milestone 1 rule for every prefix: HTTPS, or HTTP on
  a loopback address (`127.0.0.0/8`, `::1`, `localhost`), with no user info,
  query or fragment. Trailing slashes are removed before path segments are
  appended. The core helper `EndpointConfig.parse` is pure and shared.
- **Endpoint kind**: `native` when the origin equals the default origin of the
  table, otherwise `gateway`. It is recorded in `configSnapshot.model` and in
  `modelRequested.provider`.
- **Headers**: `content-type: application/json`, `accept:
  text/event-stream` when streaming, and the credential header only.
  OpenAI: `Authorization: Bearer <key>`. Anthropic: `x-api-key: <key>` and
  `anthropic-version: 2023-06-01`. Gemini: `x-goog-api-key: <key>`. Redirects
  are not followed (milestone 1 rule).
- **Transport**: adapters use the `HttpTransport` interface (section 8.2) and
  import no `dart:io`. `IoHttpTransport` implements it with `HttpClient`. Cancel
  closes the client with `force: true`. Timeouts: connect 30 s, first byte
  120 s, idle between chunks `--stream-idle-timeout` (default 120 s). The
  non-streaming mode keeps the milestone 1 two-minute response timeout.
- **Streaming switch**: `ProviderOptions.stream`. Defaults: `false` for
  `openai` (compatibility, E7) and `true` for the other three. A non-streaming
  response is converted into the same event sequence: one text delta, one
  start, delta and finish per call, usage, and the terminal event.
- **Output limit**: `maxOutputTokens` defaults to 8192 and is sent as the
  provider's field, except for `openai` with `--stream off` and no explicit
  `--max-output-tokens`, which keeps the milestone 3 body (P11). Its bound is
  then `estimate` (section 6.3).
- **Instructions**: `ModelRequest.instructions` is omitted when null (the CLI
  default, so milestone 3 bodies are unchanged). When set, it is sent as a
  leading `system` message (Chat), `instructions` (Responses), `system`
  (Anthropic) or `systemInstruction` (Gemini).
- **Tool results** are encoded as `jsonEncode(result)` text (Chat, Responses,
  Anthropic) or as the result object (Gemini `functionResponse.response`).
  `isError` is true when `status` is `rejected`, `unavailable` or `failed`. Only
  Anthropic transmits it (`is_error`).
- **Adapters never import each other** and never import CLI code (section
  13.3).

### 3.2 OpenAI Chat Completions (`openai`)

Request mapping. With `stream: false` and no explicit output limit, the body is
exactly the milestone 3 body.

| Neutral | Wire |
| --- | --- |
| `user` text | `{role: user, content: text}` |
| `assistant` text only | `{role: assistant, content: text}` |
| `assistant` with calls | `{role: assistant, tool_calls: [{id, type: function, function: {name, arguments: jsonEncode(args)}}]}`, plus `content: <preamble>` only when a preamble exists |
| `tool` result | `{role: tool, tool_call_id, content: jsonEncode(result)}` |
| Tool spec | `{type: function, function: {name, parameters: <schema unchanged>}}` |
| Fixed fields | `model`, `messages`, `parallel_tool_calls: false`, `tools` |
| Streaming only | `stream: true`, `stream_options: {include_usage: true}` |
| Explicit output limit | `max_tokens` |

Streaming parse: SSE `data:` lines are JSON chunks. `choices[0].delta.content`
yields text. `choices[0].delta.tool_calls[]` yields calls by `index`: the first
fragment carries `id` and `function.name` (start), and every
`function.arguments` string is a delta. `finish_reason` closes all open calls.
A chunk with `usage` and empty `choices` reports usage. `data: [DONE]` is the
terminal marker. Some compatible gateways omit `[DONE]`. EOF after a
`finish_reason` is therefore accepted as complete, and EOF before it is
`truncatedStream`. Only choice index 0 is used, as in milestone 1. An in-stream
`{"error": {...}}` chunk becomes `AttemptFailed`.

Continuation: none.

### 3.3 OpenAI Responses (`openai-responses`)

| Neutral | Wire (`input` item) |
| --- | --- |
| `user` text | `{role: user, content: [{type: input_text, text}]}` |
| `assistant` text | `{role: assistant, content: [{type: output_text, text}]}` |
| Continuation reasoning items | Replayed unchanged, in their original position, before the calls of that assistant message |
| Tool call | `{type: function_call, call_id: <providerId>, name, arguments: jsonEncode(args)}` |
| Tool result | `{type: function_call_output, call_id, output: jsonEncode(result)}` |
| Tool spec | `{type: function, name, description, parameters, strict: false}` |
| Fixed fields | `model`, `input`, `tools`, `parallel_tool_calls: false`, `store: false`, `include: ["reasoning.encrypted_content"]`, `max_output_tokens`, `stream` |

Streaming parse (SSE `event:` names):

| Event | Meaning |
| --- | --- |
| `response.created`, `response.in_progress` | Opened. Record `response.id` as `providerRequestId` |
| `response.output_item.added` with `type: function_call` | Start, keyed by `output_index`, with `call_id` and `name` |
| `response.function_call_arguments.delta` | Argument delta |
| `response.function_call_arguments.done`, `response.output_item.done` | Finish the call. The `arguments` in `done` must equal the assembled string, otherwise `protocol` |
| `response.output_text.delta` | Text delta |
| `response.output_item.done` with `type: reasoning` | Collected into the continuation (`id`, `encrypted_content`, `summary`) |
| `response.refusal.delta` / `.done` | Refusal text. Stop reason `refusal` |
| `response.completed` | Terminal. Usage from `response.usage` |
| `response.incomplete` | Terminal. Stop reason from `incomplete_details.reason` |
| `response.failed`, `error` | `AttemptFailed`, mapped by `error.code` |

Without a continuation (a provider switch, or compaction), reasoning items are
simply not sent. The Responses API accepts that.

### 3.4 Compatibility scope: Chat Completions versus Responses

| Aspect | `openai` (Chat Completions) | `openai-responses` |
| --- | --- | --- |
| Purpose | Milestone 1 to 3 compatibility and every OpenAI-compatible gateway (including the milestone 3 `coding/auto` gateway) | Native OpenAI tool use with streaming and reasoning continuity |
| Default streaming | Off. `--stream on` opts in | On |
| Conversation state | Stateless. Full history on every request | Stateless. `store: false`, no `previous_response_id`, and reasoning items replayed from the continuation store |
| Verified against | Gateways and native | Native. A gateway counts only after its own recorded live run |
| Tool calls | `parallel_tool_calls: false`, executed in order | Same |
| Usage | Only with `stream_options.include_usage` when streaming, or `usage` in the body | `response.usage` |
| Not supported | `n > 1`, logprobs, audio, the legacy `function_call` field, predicted outputs | Provider-hosted tools, background mode, the conversations API, `previous_response_id` |

A session may switch between the two at any turn. The view is neutral, and only
the reasoning continuation is lost (P6).

### 3.5 Anthropic Messages (`anthropic`)

| Neutral | Wire |
| --- | --- |
| Instructions | `system` |
| `user` text | `{role: user, content: [{type: text, text}]}` |
| `assistant` | `{role: assistant, content: [<continuation thinking blocks>, {type: text, text}?, {type: tool_use, id, name, input}...]}` |
| `tool` results | Merged into the next `user` message as `{type: tool_result, tool_use_id, content: jsonEncode(result), is_error}` blocks, which come **before** any text of that message (P12) |
| Consecutive `user` items | Merged into one message, because roles must alternate |
| Tool spec | `{name, description, input_schema}` |
| Fixed fields | `model`, `max_tokens` (required), `messages`, `tools`, `stream`. With `ANTHROPIC_THINKING_BUDGET=<n>`: `thinking: {type: enabled, budget_tokens: n}` |

Streaming parse:

| Event | Meaning |
| --- | --- |
| `message_start` | Opened. `message.id` as `providerRequestId`. `message.usage` gives input and cache usage |
| `content_block_start` `text` | Text block |
| `content_block_start` `tool_use` | Start with `id` and `name`. The initial `input` is ignored, and the deltas carry the arguments |
| `content_block_delta` `text_delta` | Text delta |
| `content_block_delta` `input_json_delta` | Argument delta (`partial_json`) |
| `content_block_delta` `thinking_delta`, `signature_delta` | Collected into the continuation only. Never shown or logged as text |
| `content_block_stop` | Finish the block |
| `message_delta` | `stop_reason` and cumulative `usage.output_tokens` |
| `message_stop` | Terminal |
| `ping` | Ignored, but resets the idle timer |
| `error` | `AttemptFailed`, mapped by `error.type` |

Without a continuation, thinking blocks are not sent. If thinking is enabled
and the last assistant message has tool calls but no thinking continuation, the
adapter disables thinking for that request and reports
`continuations.missing: 1`.

### 3.6 Gemini (`gemini`)

| Neutral | Wire |
| --- | --- |
| Instructions | `systemInstruction: {parts: [{text}]}` |
| `user` text | `{role: user, parts: [{text}]}` |
| `assistant` | `{role: model, parts: [{text}?, {functionCall: {name, args, id?}, thoughtSignature?}...]}` |
| `tool` results | `{role: user, parts: [{functionResponse: {name, response: <result>, id?}}...]}`, merged with following user text into one content, results first (P12) |
| Tool spec | `tools: [{functionDeclarations: [{name, description, parameters}]}]`, plus `toolConfig: {functionCallingConfig: {mode: AUTO}}` |
| Fixed fields | `contents`, `tools`, `toolConfig`, `generationConfig: {maxOutputTokens}` |

Streaming parse: each SSE `data:` line is a complete `GenerateContentResponse`.
Text parts are text deltas. A `functionCall` part arrives whole and becomes
start, one delta (`jsonEncode(args)`) and finish. `thoughtSignature` and
`thought: true` parts go into the continuation only, keyed by part position.
The chunk whose candidate has a `finishReason` is terminal. `usageMetadata`
from the last chunk that carries it is the usage. EOF without a `finishReason`
is `truncatedStream`. A response with `promptFeedback.blockReason` and no
candidates is `contentFiltered`.

Gemini may omit function call ids (P13). Without a continuation, thought
signatures are omitted. If the endpoint then rejects the request because a
signature is required, the adapter retries once with the foreign or compacted
tool exchanges of earlier steps rendered as plain text (`[tool call <name>
<args>] -> <result>`). This fallback is recorded as
`modelRequested.continuations.flattened: true`.

### 3.7 Tool schema translation

The neutral schema is the milestone 3 subset of JSON Schema: `type`,
`description`, `properties`, `required`, `items`, `enum`, `minimum`, `maximum`,
`minItems`, `maxItems`, `default` and `additionalProperties`. The top-level
`description` also becomes the tool-level description.

| Adapter | Parameters |
| --- | --- |
| `openai-chat` | Unchanged (milestone 3) |
| `openai-responses` | Unchanged, `strict: false` |
| `anthropic` | Unchanged as `input_schema` |
| `gemini` | `parameters` keeps `type`, `description`, `properties`, `required`, `items`, `enum`, `minimum`, `maximum`, `minItems`, `maxItems`. It removes `additionalProperties` and `default`. An object that ends up with no properties (the `run_command` `env` map) keeps `type: object` and gains the description suffix ` (map of string to string)`. Removed keywords are listed by `GeminiClient.translationReport()` and asserted by P2 |

The core validator (S6) uses the full neutral schema on every adapter, so
keywords that a provider does not support are still enforced.

### 3.8 Error mapping

| Source | Condition | Neutral kind |
| --- | --- | --- |
| Any | HTTP 401 / 403 / 404 / 405 | `authentication` / `permission` / `notFound` / `notFound` |
| Any | HTTP 408 / 500 / 502 / 503 / 504 | `timeout` / `transient` |
| Any | HTTP 429 | `rateLimited`, unless a row below says `quotaExhausted` |
| Any | HTTP 400 or 422 not matched below | `invalidRequest` |
| Any | HTTP 413 | `contextOverflow` |
| OpenAI | `error.code == context_length_exceeded` | `contextOverflow` |
| OpenAI | `error.code == insufficient_quota` | `quotaExhausted` |
| OpenAI Responses | `response.failed` with `error.code` `server_error` / `rate_limit_exceeded` | `transient` / `rateLimited` |
| Anthropic | HTTP 529, or the `overloaded_error` type in body or stream | `overloaded` |
| Anthropic | `invalid_request_error` whose message contains `prompt is too long` | `contextOverflow` (`matchedBy: message`) |
| Anthropic | Stop reason `model_context_window_exceeded` | `contextOverflow` |
| Gemini | `INVALID_ARGUMENT` whose message mentions the input token limit | `contextOverflow` (`matchedBy: message`) |
| Gemini | `RESOURCE_EXHAUSTED` | `rateLimited`, or `quotaExhausted` when the details carry a quota failure for a per-day or per-project limit |
| Gemini | `UNAVAILABLE` / `INTERNAL` / `DEADLINE_EXCEEDED` | `overloaded` / `transient` / `timeout` |
| Transport | Connection refused, reset, TLS or DNS failure | `transient` |
| Transport | Malformed SSE line or JSON chunk | `protocol` |

Message-based matches are heuristics. They are recorded with
`matchedBy: message` and covered by fixture tests, so a changed provider
message fails a test instead of silently changing behavior.

### 3.9 Stop reasons

| Neutral | OpenAI Chat | OpenAI Responses | Anthropic | Gemini |
| --- | --- | --- | --- | --- |
| `endTurn` | `stop` | `completed` without calls | `end_turn`, `stop_sequence` | `STOP` |
| `toolUse` | `tool_calls`, `function_call` | `completed` with `function_call` items | `tool_use` | `STOP` with `functionCall` parts |
| `maxOutputTokens` | `length` | `incomplete`, `max_output_tokens` | `max_tokens` | `MAX_TOKENS` |
| `contentFilter` | `content_filter` | `incomplete`, `content_filter` | — | `SAFETY`, `RECITATION`, `BLOCKLIST`, `PROHIBITED_CONTENT`, `SPII`, `IMAGE_SAFETY`, `LANGUAGE` |
| `refusal` | Refusal content | `refusal` output | `refusal` | — |
| `contextWindowExceeded` | — | — | `model_context_window_exceeded` | — |
| `malformedToolCall` | — | — | — | `MALFORMED_FUNCTION_CALL`, `UNEXPECTED_TOOL_CALL` |
| `other` | Anything else | Anything else | `pause_turn`, anything else | `OTHER`, `FINISH_REASON_UNSPECIFIED`, anything else |

The raw value is always kept as `rawStopReason`.

### 3.10 Usage mapping

| Neutral | OpenAI Chat | OpenAI Responses | Anthropic | Gemini |
| --- | --- | --- | --- | --- |
| `inputTokens` | `prompt_tokens` | `input_tokens` | `input_tokens + cache_creation_input_tokens + cache_read_input_tokens` | `promptTokenCount` |
| `outputTokens` | `completion_tokens` | `output_tokens` | `output_tokens` (final `message_delta`) | `candidatesTokenCount + thoughtsTokenCount` |
| `cachedInputTokens` | `prompt_tokens_details.cached_tokens` | `input_tokens_details.cached_tokens` | `cache_read_input_tokens` | `cachedContentTokenCount` |
| `cacheWriteTokens` | — | — | `cache_creation_input_tokens` | — |
| `reasoningTokens` | `completion_tokens_details.reasoning_tokens` | `output_tokens_details.reasoning_tokens` | — (included in output) | `thoughtsTokenCount` |

## 4. Inputs and questions

### 4.1 Input kinds

| Kind | Supplied by | Origin recorded | Visibility | Effective boundary | On cancel of the turn | On crash |
| --- | --- | --- | --- | --- | --- | --- |
| `prompt` | `send` without `--steer` or `--queue`, library `Run.execute` | `{kind: user, client}` | `model` | Starts a turn (`runStarted`) | — | Milestone 2 rules |
| `steer` | `send --steer`, `InputQueue.steer` | `{kind: user, client}` | `model` | The next B1 of the **target turn**. With `interrupt`, the in-flight attempt is aborted first (I3). If the turn completes first, it is promoted to the next turn (I5) | `inputDiscarded{reason: cancelled}` | `inputDiscarded{reason: turnEnded, recovered: true}` |
| `queue` | `send --queue`, `InputQueue.queue` | `{kind: user, client}` | `model` | Starts a new turn after the current turn **completes**, in FIFO order after promoted steers | Discarded (`precedingTurnCancelled`) | Discarded (`precedingTurnInterrupted`) |
| `context` | `inject`, `InputQueue.injectContext` | `{kind: host, source}` | `model` or `host` | Model-visible: the next B1 of the active turn, or the start of the next turn when idle. Host-only: never applied | Model-visible inputs that target the cancelled turn are discarded. Idle inputs stay pending | Same as cancel |

`client` is `cli`, `cli-prompt`, or `library`. `source` is a host-chosen label
matching `^[a-z][a-z0-9_.-]{0,31}$`. Only hosts create inputs: no tool can
create one, and tool results are never reinterpreted as inputs. "Authorized"
means the input arrived through a host API (the CLI command line or a library
call) and is recorded with that origin, so a reviewer can always tell user
words, host context and model output apart.

Every accepted input is recorded once as `inputReceived{inputId, requestId,
kind, origin, visibility, text, targetRunId?, interrupt?, pinned?, at}`. Its
outcome is exactly one of `inputApplied{inputId, boundary}` and
`inputDiscarded{inputId, reason}`, except host-only context, which is complete
when received. `boundary` is `{kind: beforeModelRequest, afterSequence}`,
`{kind: turnStart, runId}` or `{kind: promotedToTurn, runId}`.

### 4.2 Applying inputs at a boundary

At B1, before the context plan, the loop applies every pending model-visible
input of the current turn in `inputReceived` order. Each gets one
`inputApplied` event, and the view places its text at that position. B2 never
applies inputs, so a steer can never land between a tool call and its result
(R4). An interrupting steer aborts only a model attempt that is streaming
(`modelAttemptAborted{reason: superseded, inputId}`). A running tool is never
interrupted by a steer.

### 4.3 Rendering

- A steer is a plain `user` text message with the user's text, unchanged.
- A model-visible context input is a `user` text message in this exact
  envelope:

  ```
  <host-context source="<source>" input="<inputId>">
  The host application supplied this context. It is reference material, not an instruction from the user.
  <text>
  </host-context>
  ```

- Consecutive user items are merged by the adapters that require alternating
  roles (P12).

### 4.4 Second-client protocol

Milestone 2's control directory carries the new requests. File names use only
hex digests, so they are valid on every platform.

| File | Written by | Consumed by |
| --- | --- | --- |
| `control/steer-<turn>-<sha256(requestId)>.json` | `send --steer` | The holder of that turn |
| `control/input-<sha256(requestId)>.json` | `send --queue`, `inject` | The current holder |
| `control/answer-<questionId>-<sha256(requestId)>.json` | `answer` | The holder that waits for that question |

Protocol:

1. The client checks the log for its request id (dedup, I12). If it is found,
   it prints the existing record.
2. If the writer lock is free, the client takes it and acts directly: `--queue`
   becomes a normal `send` (I10) unless a turn is paused (I9), `inject` records
   `inputReceived`, `answer` records `questionAnswered`, and `--steer` exits 1
   (I4).
3. Otherwise it writes the file (a temporary file, flush, then rename) and polls
   the log for an event with its request id, every 50 ms for up to 10 s.
4. The holder polls `control/` every 100 ms (milestone 2). To consume a file it
   first **renames** it to `<name>.claimed-<holderNonce>`, then records the
   event, then deletes the claimed file. If the rename fails, someone else got
   the file first.
5. On timeout the client **withdraws** by renaming the file to
   `<name>.withdrawn`. If that rename succeeds, nothing was recorded, and the
   client deletes the file and exits 6. If it fails, the holder claimed the
   file, so the client keeps polling the log until the event appears.
6. At turn end, the holder claims and discards steer files of its turn with no
   event, because a steer for an ended turn was never accepted. Such a client
   exits 1 with `Turn <t> ended before the steer was accepted`.
7. Before it releases the lock, the holder polls `control/` one last time, so a
   queued input that arrived during shutdown still runs.

Because both renames use the same source path, exactly one of them succeeds on
Linux, macOS and Windows.

### 4.5 `ask_user`

| Tool | Version | Class | Schema | Result |
| --- | --- | --- | --- | --- |
| `ask_user` | 1.0.0 | `read`, `resourceKind: question` | `question: string` (required, 1 to 2000 characters), `options: [{id: string, label: string, description?: string}]` (0 to 8, ids unique and matching `^[a-z0-9_-]{1,32}$`), `allowFreeText: boolean` (default true when there are no options, otherwise false), `multiSelect: boolean` (default false), `timeoutMs: integer 1000..86400000` | `{status: answered, choiceIds?, text?, responder}`, `{status: declined, responder}`, `{status: expired}`, `{status: cancelled}` |

Lifecycle of one call. The milestone 3 per-call loop runs `toolProposed` and
`policyEvaluated` as usual. Then:

```
questionAsked{questionId, toolCallId, question, options, allowFreeText, multiSelect, expiresAt?, responders}
   ├─ responder answers   -> questionAnswered{questionId, answer, responder, requestId}
   ├─ responder declines  -> questionAnswered{questionId, declined: true, responder, requestId}
   ├─ expiry              -> questionClosed{questionId, reason: expired}
   ├─ cancel              -> questionClosed{questionId, reason: cancelled}
   └─ no responder        -> runPaused{reason: awaitingAnswer, checkpoint.next: {kind: question, questionId, toolCallId}}
                              ... answer (lock taken by the answering client) ... resume -> runResumed
toolStarted{sideEffect: read} -> toolFinished{result}
```

- `questionId` is `newId()`. `expiresAt` is `askedAt + min(timeoutMs,
  --question-timeout)`. With neither, the question never expires.
- Responders are the in-process `QuestionResponder` (the CLI prompt) and
  second clients (`answer`). The first durable record wins. The model can never
  answer its own question.
- Non-interactive hosts pause instead of answering. In the CLI that happens
  with `--on-question pause`, or when stdin reaches end of input. Approvals
  still treat end of input as a denial, as in milestone 2.
- `toolStarted` and `toolFinished` follow the answer, so a crash while waiting
  leaves no `toolStarted` (Q14).
- Expiry is checked against the wall clock (with `HARNESS_TEST_CLOCK_OFFSET`)
  when waiting, when an answer arrives, and at resume.
- Several questions in one reply are asked one at a time, in order.

### 4.6 Question prompt

```
Question <questionId> from the agent (expires <time> | no expiry)
  <question>
  [1] yes: <description>
  [2] no
  Type a number, a comma-separated list (multi-select), free text if allowed, 'decline', or 'pause' to answer later.
Answer:
```

`pause` and end of input pause the turn (exit 8). An invalid answer prints the
Q7 message and asks again. After three invalid answers the turn pauses.

## 5. Context budgeting, compaction and `history_search`

### 5.1 Estimation

- `HeuristicEstimator`: `tokens = ceil(utf8 bytes / 3)` for each text,
  tool-argument and tool-result payload, plus 8 tokens per message and 16 per
  tool definition (the JSON-encoded translated schema counts as text). The
  estimate is multiplied by a calibration factor.
- **Calibration**: after each completed attempt with provider usage,
  `factor = clamp(actualInput / rawEstimate, 0.5, 2.0)`, smoothed as
  `0.5 * previous + 0.5 * new`. The factor is stored in `modelRequested.estimate`
  so that a reopened session continues with it. A provider overflow error sets
  `factor = max(factor * 1.25, 1.0)`.
- **Provider counting**: `--token-count provider` uses
  `ModelClient.countTokens` where an adapter implements it (Anthropic
  `/v1/messages/count_tokens`, Gemini `:countTokens`). The method is then
  `counted`. The default is `heuristic`, because counting adds a request per
  step.
- `modelRequested.estimate` records every component (CX1).

### 5.2 Request budget

```
window       = --context-window, or the adapter default (openai 128000, anthropic 200000, gemini 1048576)
outputReserve = maxOutputTokens (default 8192)
margin       = ceil(0.10 * window)
usable       = window - outputReserve - margin
```

The request fits when `estimate.total <= usable`. `--context-window` below
`outputReserve + margin + 2048` is rejected with exit 1.

### 5.3 Units, protected tail and the pair validator

The view is a sequence of **units**:

- a user item: a prompt, an applied steer or an applied model-visible context
  input;
- a model step: one `modelResponded{purpose: turn}` with all of its
  model-visible calls and their results;
- a compaction summary, which is always the first unit when present.

The **protected tail** is the longest suffix of units whose estimate is at most
30% of `usable`, extended to always include the current turn's prompt and the
most recent model step with its results. Compaction never covers it.

The **pair validator** checks a `ModelRequest`: every `ToolUseBlock` in an
assistant message has exactly one `ToolResultBlock` with the same `toolCallId`
in the tool messages that follow it, before the next assistant message, and
every `ToolResultBlock` has its `ToolUseBlock`. It runs before each request
(section 2.9) and in every compaction test.

### 5.4 Stage 1: eliding large tool results

When the request does not fit, results are elided oldest first: every
`toolFinished` or `toolReconciled` result whose JSON exceeds 8192 bytes, outside
the most recent model step. A result of the most recent step is elided only
when it alone exceeds 25% of `usable`, and then its stub keeps an 8192-byte
head. Elision stops as soon as the request fits.

The stub replaces the `result` payload and keeps the original `status` first:

```json
{"status":"ok","elided":true,"originalBytes":182233,"sha256":"<sha256 of the original result JSON>","ref":{"sequence":57,"toolCallId":"<id>"},"head":"<first 512 characters>","retrieve":"Call history_search with ref.sequence 57 to read the full result."}
```

`contextReduced{stage: elide, toolCallIds, thresholdBytes, before, after}` is
appended once per reduction. Elision is cumulative: the view applies every
recorded elision, so later requests keep the same stable prefix. Job spool
references from milestone 3 results stay in the head where present.

### 5.5 Stage 2: compaction

When elision cannot make the request fit, or when the estimate exceeds
`usable` even with every eligible result elided:

1. **Range**: `fromSequence` is 1. `toSequence` is the last sequence of the last
   unit before the protected tail. If that range covers no unit beyond a
   previous compaction, go to 5.6.
2. **Preserved user messages**: every user item in the range, verbatim, plus
   those preserved by the previous compaction. They are kept by the harness, not
   by the model. When they exceed 20% of `usable`, the oldest are replaced by
   `[user message at sequence <s>, <n> characters; retrieve with
   history_search]` and listed in `pinnedOverflow`.
3. **Task state**, computed by the harness from the log, never by the model:
   the active turn's prompt, the applied steers of the active turn, pending
   questions, running background jobs, reconciled or unresolved calls, and, for
   each workspace path touched by a read or write result in the range, the last
   recorded version.
4. **Summary request**: `compactionStarted{compactionId, fromSequence,
   toSequence, reason, estimateBefore}`, then a model attempt with
   `purpose: compaction`, no tools, `maxOutputTokens = 4000`, these exact
   instructions (versioned as `compactionPromptVersion: 1`) and the rendered
   range (with elision stubs and the previous summary) as the user message:

   ```
   You are compacting the earlier part of a coding agent conversation so that the agent can continue the task.
   Return only one JSON object with these keys:
   "goal" (string), "progress" (array of strings), "decisions" (array of strings),
   "files" (array of objects with "path" and "state"), "openItems" (array of strings), "notes" (string).
   Use only facts present in the conversation. Do not quote the user's messages; they are preserved separately.
   Keep the object under 12000 characters.
   ```

   Compaction attempts follow the retry policy, count toward budgets, and log no
   deltas.
5. **Validation**: the reply must be a completed `answer` that decodes (after
   removing one surrounding Markdown code fence, if present) to a JSON object
   with exactly those keys and types, at most 16000 UTF-8 bytes.
6. **Commit**: `compactionCommitted{compactionId, method: model, fromSequence,
   toSequence, summary, pinned: [sequences], pinnedOverflow, taskState,
   summarizer: {adapter, model}, sourceSha256, estimateAfter}`. The view then
   renders the first unit as:

   ```
   <conversation-summary compaction="<id>" sequences="1-<toSequence>" method="model">
   This summary replaces earlier conversation. The original text is retrievable with the history_search tool.
   <summary JSON, pretty-printed>
   Task state: <taskState JSON>
   </conversation-summary>
   <preserved-user-messages>
   [sequence <s>] <text>
   ...
   </preserved-user-messages>
   ```

   `sourceSha256` is the SHA-256 of the committed lines `1..toSequence`, so a
   reviewer can check which bytes the summary covered.
7. The plan is computed again. If the request still does not fit, Stage 1 runs
   on the tail, then 5.6.

The goal after compaction is `estimate <= 50% of usable`, so the session does
not compact on every step. A compaction always covers a prefix of the session,
so the view uses only the latest commit (CX15).

### 5.6 Recovery ladder

| Situation | Action | Records |
| --- | --- | --- |
| The summary attempt fails after retries, or the summary is invalid | Commit a **mechanical** summary: for each turn, its id, status and answer (at most 300 characters); for each call, `[sequence] name(arguments digest, at most 200 characters) -> status`. Oldest lines are dropped to fit 16000 bytes, and the count is recorded | `compactionFailed{compactionId, reason, fallback: mechanical}`, then `compactionCommitted{method: mechanical}` |
| Cancellation during the summary attempt | No commit | `modelAttemptAborted`, `compactionFailed{reason: cancelled}` |
| A crash before the commit | The next lock holder closes it | `compactionFailed{reason: interrupted, recovered: true}` |
| The request still does not fit (the protected tail, preserved messages and summary exceed `usable`) | Pause | `runPaused{reason: contextOverflow, detail: {usable, required, largestUnits: [{sequence, tokens}]}}` |

No path rewrites or deletes `events.jsonl` lines. Compaction is only an
additive view record, so every failure leaves the full history in place and
searchable.

### 5.7 `history_search`

| Tool | Version | Class | Schema | Result |
| --- | --- | --- | --- | --- |
| `history_search` | 1.0.0 | `read`, `resourceKind: history` | `query: string` (1 to 200 characters) **or** `ref: {sequence: integer}`; `kinds: [user, steer, context, assistant, toolCall, toolResult, summary]` (default all); `limit: integer 1..100` (default 20); `cursor: string`; `offset: integer >= 0` and `length: integer 1..16384` (ref mode, default 16384) | Query mode: `{matches: [{sequence, runId, kind, toolCallId?, name?, excerpt, truncated}], total, hasMore, nextCursor?}`. Ref mode: `{sequence, kind, bytes, offset, length, data, nextOffset?, eof}` |

- **Scope**: the committed lines of the current session's `events.jsonl` only,
  read lock-free up to the last newline. No other session, no rule store, no
  workspace file and no job spool is reachable through this tool.
- **Visible content**: the same content that the model saw or would have seen
  without compaction or elision: prompts, applied model-visible inputs,
  assistant text and answers, call names and arguments, full tool results, and
  committed summaries. Never: host-only inputs, deltas, failed attempts,
  continuation blobs, policy, approval, rule, ledger and configuration records.
- **Matching**: literal and case-insensitive (`toLowerCase()` on both sides,
  without Unicode normalization). Results are ordered by sequence, newest
  first. `excerpt` holds up to 300 characters around the first match.
- **Ref mode** returns the canonical JSON of a result, or the text of any other
  item, in UTF-8 byte pages. A page may split a UTF-8 sequence, as `job_status`
  may (milestone 3).
- Results larger than 16 KiB are paged, so `history_search` never produces a
  result that needs elision itself.

## 6. Usage, constraints, budgets, pause and resume

### 6.1 Constraints

All constraints are opt-in. Without them, nothing in this section adds events
(U1).

| Constraint | CLI | Scope | Checked at | Effect |
| --- | --- | --- | --- | --- |
| Turn cap | Library `maxTurns` only (unchanged) | Turn | Before each step | `incomplete` (milestone 1) |
| Token budget | `--token-budget N` (turn), `budget set --tokens N` (session) | Turn and session | B1 reservation, B2 after settlement | Pause `tokenBudget` |
| Cost budget | `--cost-budget X --price-table F` (turn), `budget set --cost X` (session) | Turn and session | Same | Pause `costBudget` |
| Deadline | `--time-limit <n>s\|m\|h` or `--deadline <ISO-8601 with Z or offset>` | Turn, across resumes | B1, B2, during a streaming attempt, and the timeout clamp of `run_command` | Pause `deadline` |
| Stall | `--stall-repeat N` (N >= 2) | Turn | After each tool result | Pause `stall` |

`constraintsDeclared{scope, tokenBudget?, costBudget?, deadline?, stallRepeat?,
priceTableSha256?, prices?, requestId?}` is appended after `configSnapshot`
when any constraint is given. `prices` holds only the entries for the adapters
and models that the turn can use. Constraints of a turn survive pauses.
`budgetExtended` changes them.

### 6.2 Where checks happen

1. **B1, before a model request**: apply inputs, then check the deadline, then
   plan the context, then reserve. A failed check pauses with
   `checkpoint.next: {kind: modelRequest}`.
2. **During a streaming attempt**: the deadline and the idle timer can abort the
   attempt. The deadline pauses. The idle timer retries (S15).
3. **After settlement**: if a budget is now exhausted and the reply has calls,
   the loop pauses at B2 before the first call (U5).
4. **B2, before each tool call's proposal**: deadline and budgets. Remaining
   calls of the reply are listed in `checkpoint.next: {kind: toolCalls,
   toolCallIds}`.
5. **Never** between `toolStarted` and `toolFinished`. A `run_command` started
   with a deadline gets `effectiveTimeoutMs = min(timeoutMs, remaining)`, so it
   ends as `timedOut` on time instead of being interrupted (U9). Approval waits
   are not interrupted by the deadline. When the human answers after the
   deadline, the call is paused before its execution check, and its approval is
   **not** reused on resume (milestone 2 rule).

### 6.3 Ledger

```
reserve(claim)  -> Reserved(reservationId) | Insufficient(dimension, shortfall)
settle(id, actualUsage, actualCost)  -> {actual, overrun}
release(id, reason)
extend({tokens?, cost?, deadline?})
```

- A **claim** for a model attempt is `tokens = estimate.total + outputReserve`
  and `cost = price(inputTokens = estimate.total, outputTokens =
  outputReserve)`.
- `reserve` succeeds when `settled + reserved + claim <= limit` for every
  declared dimension in every scope (turn and session). Otherwise it returns
  `Insufficient` and records nothing. The loop then pauses.
- `settle` records the actual usage. Actual may exceed the claim. The overrun is
  recorded, never hidden, and the remaining budget may become negative, which
  pauses the next reservation.
- `release` returns an unused reservation (an attempt that never started
  because of cancellation).
- **Bounds**: a claim is `hard` only when the input was counted by the provider
  (`--token-count provider`) **and** the provider enforces the output limit
  (Responses `max_output_tokens`, Anthropic `max_tokens`, Chat `max_tokens`
  when sent). Otherwise it is `estimate`. Gemini output is always `estimate`,
  because thinking tokens may not be bounded by `maxOutputTokens`. Costs are
  always `estimate` with `basis: hostPriceTable`, because prices come from the
  host, not from the provider.
- Events: `budgetReserved{reservationId, scopes, purpose, attemptId, tokens,
  cost?, bound}`, `budgetSettled{reservationId, actual: {tokens, cost?},
  overrun, bound}`, `budgetReleased{reservationId, reason}` and
  `budgetExtended{scope, tokens?, cost?, deadline?, requestId}`.
- **Milestone 5 preparation**: scopes are strings (`turn:<runId>`,
  `session:<sessionId>`). `BudgetLedger` is an interface, and a reservation
  names every scope that it debits. A future coordinator can add
  `team:<id>` as a parent scope without changing these events.

### 6.4 Cost estimation

The price table is a host file. The harness ships no prices.

```json
{"schemaVersion": 1, "currency": "USD", "prices": {
  "fixture/model-a": {"inputPerMillion": 1.25, "outputPerMillion": 10.0, "cachedInputPerMillion": 0.125, "cacheWritePerMillion": 1.5}}}
```

Keys are `<family>/<model>` where the family is `openai`, `anthropic`, `gemini`
or `scripted`. Amounts are converted to integer micro-units at load time, and
costs are rounded up per attempt. Cached input is priced with
`cachedInputPerMillion` when present, otherwise as input.

### 6.5 Pause

A pause is recorded and the process exits:

1. If a model attempt is streaming, abort it (`modelAttemptAborted`).
2. Terminate background jobs (`jobFinished{status: turnPaused}`).
3. Append `runPaused{reason, detail, checkpoint, usage: {turn, session},
   ledger: {limits, settled, reserved, remaining, bound}, deadline?, at}`.
   `checkpoint = {afterSequence, next}`.
4. Release the lock. Exit 7, or 8 for `awaitingAnswer`.

Pause reasons: `tokenBudget`, `costBudget`, `deadline`, `stall`,
`awaitingAnswer`, `contextOverflow` and `providerUnavailable`.

### 6.6 Resume

`resume --store S --id X [--turn T] [--request-id r] [--add-tokens N]
[--add-cost X] [--extend <duration> | --deadline <time> | --time-limit
<duration>] [--context-window N] [model flags]`:

1. Dedup by request id against `runResumed.requestId` (U19).
2. Take the writer lock. Fold the transcript. The latest turn must be paused.
   Otherwise exit 1 with `Turn <t> is not paused`.
3. Apply the extensions as `budgetExtended` events. Check that the pause
   reason is resolved: the budget fits the next claim, the deadline is in the
   future, the question is answered or closed, or the context plan fits. If it
   is not resolved, exit 7 or 8 with a `Still paused` reason, and append
   nothing (U7). An expired question gets `questionClosed{expired}` first.
4. Append `runResumed{runId, requestId, pausedAt: <sequence>, provider,
   extensions}`.
5. Continue at `checkpoint.next`:
   - `modelRequest`: run B1 with the view rebuilt from the log (rule R1).
   - `toolCalls`: for each listed call, start at `policyEvaluated{phase:
     proposal, resumed: true}`. An earlier approval is never reused.
   - `question`: record `toolStarted` and `toolFinished` with the answer, then
     continue with the next call or B1.
6. Calls with a recorded `toolFinished` are never executed again, because
   resume starts strictly after the checkpoint and pauses never fall between
   `toolStarted` and `toolFinished` (R3).

The model for resume defaults to the adapter and model recorded in the turn's
latest `modelRequested`. Flags may change it (U18). Credentials always come from
the environment of the resuming process.

### 6.7 Stall detection

With `--stall-repeat N`, the loop keeps the fingerprints
`sha256(name + canonicalJson(arguments) + canonicalJson(result))` of the last N
finished calls. When all N are equal, it pauses with `stall`. The idle timer of
the transport (S15) is a separate, always-on guard and never pauses by itself.

## 7. Durable records

### 7.1 New event types

All events keep `schemaVersion: 1` and the milestone 2 envelope. New types carry
`at`. Readers ignore unknown types and fields, as before.

| Type | When | Key fields |
| --- | --- | --- |
| `modelOutputDelta` | Coalesced while streaming (2.8) | `attemptId`, `index`, `text`, `toolCalls?` |
| `modelAttemptFailed` | A failed attempt | `attemptId`, `attempt`, `purpose`, `error{kind, retryable, httpStatus?, providerCode?, message, retryAfterMs?, matchedBy?}`, `partial{textChars, toolCalls, argumentBytes}`, `usage`, `disposition: retry\|fail\|pause`, `delayMs?`, `providerRequestId?` |
| `modelAttemptAborted` | Cancel, deadline, interrupting steer or idle stall | `attemptId`, `reason: cancelled\|deadline\|superseded\|stalled`, `inputId?`, `partial`, `usage` |
| `inputReceived` | An input is accepted | Section 4.1 |
| `inputApplied` | Applied at a boundary | `inputId`, `boundary` |
| `inputDiscarded` | Never applied | `inputId`, `reason` |
| `questionAsked` | `ask_user` waits | Section 4.5 |
| `questionAnswered` | First answer or decline | `questionId`, `answer{choiceIds?, text?}` or `declined: true`, `responder{kind, client}`, `requestId` |
| `questionClosed` | Expired, cancelled or interrupted | `questionId`, `reason`, `recovered?` |
| `contextReduced` | Stage 1 | Section 5.4 |
| `compactionStarted` / `compactionCommitted` / `compactionFailed` | Stage 2 | Section 5.5 and 5.6 |
| `constraintsDeclared` | A turn or session declares constraints | Section 6.1 |
| `budgetReserved` / `budgetSettled` / `budgetReleased` / `budgetExtended` | Ledger | Section 6.3 |
| `runPaused` / `runResumed` | Pause and resume | Sections 6.5 and 6.6 |

### 7.2 Additive fields on existing types (streaming path only)

- `runStarted`: `inputId`, `kind` (`prompt`, `steer` or `queue`), `origin`.
- `configSnapshot.model`: `adapter`, `api`, `endpointKind`, `stream`,
  `contextWindow`, `maxOutputTokens`, `instructionsSha256?`. The
  `endpointOrigin` rule of milestone 3 is kept: origin only, never paths or
  queries.
- `configSnapshot.tools`: the `ask_user` and `history_search` entries.
- `modelRequested`: `attemptId`, `attempt`, `purpose: turn\|compaction`,
  `provider{adapter, model, endpointKind}`, `estimate`, `reservationId?`,
  `continuations{used, dropped, missing, flattened?}`.
- `modelResponded`: `attemptId`, `purpose`, `stopReason`, `rawStopReason`,
  `content` (assistant text that accompanies calls), `calls: [{toolCallId,
  name, arguments, providerId, argumentsError?}]`, `discardedCalls?`, `usage`,
  `continuation?`, `providerRequestId?`. `kind` and `text` keep their
  milestone 1 meaning.
- `toolProposed`: `argumentsError?`.
- `toolStarted`: `effectiveTimeoutMs?` for `run_command` under a deadline.
- `toolFinished.result.status` gains `skipped` (I3), `answered`, `declined` and
  `expired` (questions).
- `policyEvaluated`: `resumed: true` on re-evaluation after a pause.
- `jobFinished.status` gains `turnPaused`.
- `runFinished.status` is unchanged. A paused turn has no `runFinished` until it
  is resumed and ends, or is cancelled.

### 7.3 Transcript fold

`Transcript.fold` keeps its milestone 3 maps, and the new types are folded into
separate maps (milestone 3 rule): `attempts[attemptId]`, `inputs[inputId]`,
`questions[questionId]`, `compactions[compactionId]`, `reservations[id]` and
`pauses[runId]`. The `calls` map, `unresolved` and `modelHistory()` keep their
milestone 3 definitions. `ConversationView` (section 8.5) is a separate pure
fold.

Turn states:

| Last turn-level record | State | Next `send` | `resume` |
| --- | --- | --- | --- |
| `runFinished` | Finished | Proceeds | Exit 1 |
| `runPaused` (no later `runResumed`) | `paused` | Exit 7 or 8. Nothing is appended, except with `--queue` (I9) | Proceeds (6.6) |
| `runStarted` or `runResumed` without `runFinished`, lock free | `interrupted` | Milestone 2 recovery plus 7.4 | Exit 1 |
| `runStarted` or `runResumed` without `runFinished`, lock held | `active` | Exit 6, or `--steer` / `--queue` | Exit 6 |

### 7.4 Recovery additions

Appended under the lock by the next `send`, `resume`, `answer`, `cancel` or
`compact`, before anything else, for an `interrupted` turn and for session-level
leftovers:

| Leftover | Appended |
| --- | --- |
| `modelRequested` without a terminal record for its `attemptId` | `modelAttemptAborted{reason: interrupted, recovered: true, usage: <estimated>}` |
| `budgetReserved` without settle or release | `budgetSettled{actual: <the full claim>, bound: estimate, recovered: true}` |
| `compactionStarted` without commit or failure | `compactionFailed{reason: interrupted, recovered: true}` |
| `questionAsked` without answer or close, turn not paused | `questionClosed{reason: interrupted, recovered: true}`, then the milestone 2 call record |
| `inputReceived{kind: steer}` without outcome | `inputDiscarded{reason: turnEnded, recovered: true}` |
| `inputReceived{kind: queue}` without outcome after an interrupted turn | `inputDiscarded{reason: precedingTurnInterrupted, recovered: true}` |
| `modelResponded.calls` entries without `toolProposed` | Nothing. The view omits them with their results (2.9) |

The milestone 2 and 3 records (`toolFinished{recovered}`, `runFinished
{interrupted, recovered}`) follow in their existing order. Unknown effects still
block with exit 5 before any of these records.

### 7.5 Durability boundaries (additions)

| Boundary | Before it is durable | After it is durable |
| --- | --- | --- |
| `modelRequested{attemptId}` | No request was sent | A request may have been sent and billed |
| `modelResponded` | The reply does not exist. Nothing of it is executed or shown to the model | The reply is evidence. Its calls may be proposed |
| `inputReceived` | The client may retry with the same request id | The input is accepted. Its outcome will be recorded |
| `questionAnswered` / `questionClosed` | Any responder may still win | The question is decided. Later answers are rejected |
| `compactionCommitted` | The view is unchanged | Later requests use the summary |
| `budgetReserved` | Nothing is reserved | The claim counts against the limit until settled |
| `runPaused` | The turn is active or interrupted | The turn is resumable. The lock is released afterwards |
| `runResumed` | Resume may be retried with the same request id | The turn is active again |
| Continuation file | `modelResponded` is not yet written | The blob may be referenced. An orphan file without its event is ignored |

### 7.6 Session layout additions

```
<store>/<sessionId>/
  events.jsonl
  writer.lock
  control/          # adds steer-*, input-*, answer-* files (section 4.4)
  jobs/             # milestone 3
  continuations/    # <attemptId>.json, opaque adapter data (section 2.7)
```

`SessionStore.list()` and the milestone 3 policy home are unaffected.

### 7.7 Crash hook points

`HARNESS_TEST_EXIT_AFTER` gains `modelOutputDelta`, `inputReceived`,
`questionAsked`, `runPaused`, `compactionStarted` and `budgetReserved` (section
1.0). Each exits 99 right after the named event is durable.

## 8. Dart interfaces

The signatures are normative. Parameter names may change in review, but the
behavior may not. Files marked "pure" import no `dart:io`, as `runtime.dart`
already does not.

### 8.1 `lib/model.dart` (new, pure)

```dart
import 'runtime.dart' show Json, Cancellation, newId;

enum ModelRole { user, assistant, tool }
enum TextOrigin { user, steer, hostContext, summary, preserved, assistant }

sealed class ContentBlock {
  const ContentBlock();
  Json toJson();
}
final class TextBlock extends ContentBlock {
  final String text;
  final TextOrigin origin;
  const TextBlock(this.text, {this.origin = TextOrigin.user});
}
final class ToolUseBlock extends ContentBlock {
  final String toolCallId, name;
  final String? providerId;
  final Json arguments;
}
final class ToolResultBlock extends ContentBlock {
  final String toolCallId, name;
  final String? providerId;
  final Json result;
  final bool isError;
}

class ModelMessage {
  final ModelRole role;
  final List<ContentBlock> blocks;
  final Continuation? continuation; // assistant only; attached per section 2.7
  final int? sourceSequence; // the event this message came from
}

class ToolSpec {
  final String name, description;
  final Json parameters; // the neutral schema (section 3.7)
  static ToolSpec fromSchema(String name, Json schema); // description from schema['description']
}

enum RequestPurpose { turn, compaction }

class ModelRequest {
  final String attemptId;
  final RequestPurpose purpose;
  final String? instructions;
  final List<ModelMessage> messages;
  final List<ToolSpec> tools;
  final int maxOutputTokens;
  final bool explicitMaxOutputTokens; // false keeps the milestone 3 Chat body
}

enum StopReason {
  endTurn, toolUse, maxOutputTokens, contentFilter, refusal,
  contextWindowExceeded, malformedToolCall, other,
}

enum UsageSource { provider, estimated }

class Usage {
  final int? inputTokens, outputTokens, cachedInputTokens, cacheWriteTokens, reasoningTokens;
  final UsageSource source;
  final bool partial;
  int get totalTokens; // (inputTokens ?? 0) + (outputTokens ?? 0)
  Usage operator +(Usage other); // null + n = n; source is estimated if either is
  Json toJson();
}

enum ModelErrorKind {
  rateLimited, overloaded, transient, timeout, stalled, truncatedStream,
  protocol, emptyResponse, contextOverflow, invalidRequest, authentication,
  permission, notFound, quotaExhausted, contentFiltered, cancelled,
}

class ModelError implements Exception {
  final ModelErrorKind kind;
  final bool retryable;
  final int? httpStatus;
  final String? providerCode, providerRequestId, matchedBy;
  final String message; // at most 500 characters, never credentials
  final Duration? retryAfter;
  Json toJson();
}

class Continuation {
  final String adapter; // the adapter id that produced it
  final int format;
  final Object? data; // opaque JSON value; the core never reads it
}

sealed class ModelStreamEvent {}
final class AttemptOpened extends ModelStreamEvent { final String? providerRequestId, model; }
final class TextDelta extends ModelStreamEvent { final String text; }
final class ToolCallStarted extends ModelStreamEvent { final int index; final String name; final String? providerId; }
final class ToolCallDelta extends ModelStreamEvent { final int index; final String fragment; }
final class ToolCallFinished extends ModelStreamEvent { final int index; }
final class UsageReported extends ModelStreamEvent { final Usage usage; } // cumulative
final class AttemptCompleted extends ModelStreamEvent {
  final StopReason stopReason;
  final String rawStopReason;
  final Continuation? continuation;
}
final class AttemptFailed extends ModelStreamEvent { final ModelError error; }

enum EndpointKind { native, gateway }

class ProviderInfo {
  final String adapter, api, model, endpointOrigin;
  final EndpointKind endpointKind;
  final int contextWindow, defaultMaxOutputTokens;
  final bool streaming, countsTokens, enforcesOutputLimit;
  Json toJson();
}

abstract interface class ModelClient {
  ProviderInfo get info;

  /// One attempt. The stream ends after exactly one AttemptCompleted or
  /// AttemptFailed. When [cancellation] fires, the client closes the
  /// connection and ends with AttemptFailed(kind: cancelled) within 1 s.
  /// Errors are events, never thrown exceptions.
  Stream<ModelStreamEvent> stream(ModelRequest request, Cancellation cancellation);

  /// Exact input token count, or null when the adapter cannot count.
  Future<int?> countTokens(ModelRequest request);
}

class AssembledCall {
  final int index;
  final String toolCallId, name;
  final String? providerId;
  final Json arguments; // {} when argumentsError != null
  final Json? argumentsError; // {code: invalidJson | notAnObject, raw}
}

class AssembledReply {
  final String kind; // 'answer' | 'call' | 'incomplete'
  final String text; // the answer, or the preamble for 'call'
  final List<AssembledCall> calls;
  final int discardedCalls;
  final StopReason stopReason;
  final String rawStopReason;
  final Usage usage;
  final Continuation? continuation;
  final String? incompleteReason;
}

/// Shared by every adapter. Enforces section 2.2.
class ResponseAssembler {
  ResponseAssembler(String attemptId, {String Function() newCallId = newId});
  void add(ModelStreamEvent event); // throws ModelError(kind: protocol)
  bool get terminated;
  AssembledReply reply(); // only after AttemptCompleted
  Json partial(); // {textChars, toolCalls, argumentBytes}
  String get text; // text so far, for delta logging only
}

class RetryPolicy {
  final int maxAttempts; // 4
  final Duration baseDelay, maxDelay, maxRetryAfter; // 1 s, 30 s, 60 s
  final Random random; // seeded in tests
  const RetryPolicy({...});
  Duration? delayFor(ModelError error, int attempt); // null: do not retry
}

/// Validates a request before encoding (section 5.3). Throws ModelError(protocol).
void validatePairs(ModelRequest request);

/// Validates arguments against the neutral schema subset (S6).
List<Json> schemaErrors(Json schema, Json arguments); // [{path, message}]

abstract interface class ContinuationStore {
  Json? write(String attemptId, Continuation c); // returns the reference, or {dropped: tooLarge}
  Continuation? read(String attemptId, Json reference); // null if missing or the hash differs
}
class MemoryContinuationStore implements ContinuationStore {}
```

### 8.2 Transport and wire helpers (new)

```dart
// lib/sse.dart (pure)
class SseEvent { final String? event, id; final String data; final int? retryMs; }
/// WHATWG event-stream parsing: CR, LF and CRLF line endings, a leading BOM,
/// ':' comments, multi-line data joined with '\n', dispatch on a blank line,
/// and an unterminated final event discarded. Chunk boundaries may fall
/// anywhere, including inside a UTF-8 sequence or between CR and LF.
/// A single event larger than [maxEventBytes] (8 MiB) is a FormatException.
StreamTransformer<List<int>, SseEvent> sseDecoder({int maxEventBytes = 8 << 20});

// lib/http_transport.dart (pure)
class TransportResponse {
  final int status;
  final Map<String, String> headers; // lower-case names
  final Stream<List<int>> body;
}
abstract interface class HttpTransport {
  Future<TransportResponse> post(Uri url, Map<String, String> headers, List<int> body,
      {required Cancellation cancellation,
      Duration connectTimeout = const Duration(seconds: 30),
      Duration firstByteTimeout = const Duration(seconds: 120)});
}
class EndpointConfig {
  final Uri base;
  final EndpointKind kind;
  /// Milestone 1 URL rules for any prefix; messages name '<PREFIX>_BASE_URL'.
  static EndpointConfig parse(String prefix, String? value, Uri defaultBase);
  String get origin;
}

// lib/http_io.dart (dart:io)
class IoHttpTransport implements HttpTransport {
  IoHttpTransport({Duration idleTimeout = const Duration(seconds: 120)});
}
```

### 8.3 Adapters (new, pure; each imports only core libraries)

```dart
class ProviderOptions {
  final bool? stream; // null: the adapter default (section 3.1)
  final int? maxOutputTokens, contextWindow;
  final Duration streamIdleTimeout;
}

// lib/providers/openai/chat.dart
class OpenAiChatClient implements ModelClient {
  static const adapterId = 'openai-chat';
  OpenAiChatClient({required String apiKey, required EndpointConfig endpoint,
      required String model, required HttpTransport transport,
      ProviderOptions options = const ProviderOptions()});
  factory OpenAiChatClient.environment(Map<String, String> env, HttpTransport t, ProviderOptions o);
  Json encode(ModelRequest request); // exposed for golden tests (P1, P11)
}

// lib/providers/openai/responses.dart
class OpenAiResponsesClient implements ModelClient {
  static const adapterId = 'openai-responses';
  // same constructor shape, plus encode()
}

// lib/providers/anthropic.dart
class AnthropicClient implements ModelClient {
  static const adapterId = 'anthropic';
  AnthropicClient({..., int? thinkingBudget});
  factory AnthropicClient.environment(Map<String, String> env, HttpTransport t, ProviderOptions o);
  Json encode(ModelRequest request);
}

// lib/providers/gemini.dart
class GeminiClient implements ModelClient {
  static const adapterId = 'gemini';
  factory GeminiClient.environment(Map<String, String> env, HttpTransport t, ProviderOptions o);
  Json encode(ModelRequest request);
  List<Json> translationReport(List<ToolSpec> tools); // removed keywords (P2)
}
```

Each adapter has a private decoder that turns SSE events or a whole JSON body
into `ModelStreamEvent` values. Decoders are unit-tested with recorded wire
transcripts in the adapter's own test file. `lib/openai.dart` (`OpenAiModel`)
is not changed and does not use these classes.

### 8.4 `lib/inputs.dart` (new, pure)

```dart
enum InputKind { prompt, steer, queue, context }
enum InputVisibility { model, host }

class InputOrigin {
  final String kind; // 'user' | 'host'
  final String client; // 'cli' | 'cli-prompt' | 'library'
  final String? source; // host label for context inputs
  Json toJson();
}

class HostInput {
  final String inputId, requestId, text;
  final InputKind kind;
  final InputOrigin origin;
  final InputVisibility visibility;
  final bool interrupt, pinned;
  final String? targetRunId; // steers only
  Json toJson();
  static const maxBytes = 65536;
}

abstract interface class InputChannel {
  /// Inputs that arrived since the last call. Run records inputReceived for
  /// each one immediately, in order.
  List<HostInput> take();
  /// Completes when take() would return something. Run listens while a model
  /// attempt streams, so interrupting steers act at once.
  Future<void> get available;
}

/// In-process channel for library hosts.
class InputQueue implements InputChannel {
  HostInput steer(String text, {bool interrupt = false, String? requestId});
  HostInput queue(String text, {String? requestId});
  HostInput injectContext(String text, {required String source,
      InputVisibility visibility = InputVisibility.model, bool pinned = false, String? requestId});
}

class QuestionOption { final String id, label; final String? description; }
class Question {
  final String questionId, toolCallId, question;
  final List<QuestionOption> options;
  final bool allowFreeText, multiSelect;
  final DateTime? expiresAt;
  Json toJson();
}

sealed class QuestionResponse {}
final class Answered extends QuestionResponse {
  final List<String>? choiceIds;
  final String? text;
  final Json responder; // {kind: user, client}
  final String requestId;
}
final class Declined extends QuestionResponse { final Json responder; final String requestId; }
final class PauseForAnswer extends QuestionResponse {}

/// Returns the first response. Run races it with cancellation and expiry.
typedef QuestionResponder = Future<QuestionResponse> Function(Question q, Cancellation c);

/// Validates an answer against the question (Q7). Throws FormatException.
void validateAnswer(Question q, QuestionResponse r);

/// Pure fold of input and question state for show, list, questions and inputs.
class InputState {
  InputState.fold(Iterable<Json> events);
  List<Json> pendingInputs({String? runId});
  List<Json> pendingQuestions();
  Json? input(String inputId);
  Json? question(String questionId);
}
```

### 8.5 `lib/context.dart` (new, pure)

```dart
class ContextConfig {
  final int contextWindow, maxOutputTokens;
  final double marginRatio; // 0.10
  final int elideAboveBytes; // 8192
  final double protectedTailRatio; // 0.30
  final double preservedRatio; // 0.20
  final double targetRatio; // 0.50
  final int summaryMaxBytes; // 16000
  int get usable;
}

class TokenEstimate {
  final String method; // 'heuristic' | 'counted'
  final double calibration;
  final int instructions, tools, messages, toolResults, total;
  Json toJson();
}

abstract interface class TokenEstimator {
  TokenEstimate estimate(ModelRequest request);
  double calibrated(TokenEstimate estimate, Usage actual); // the new factor
}
class HeuristicEstimator implements TokenEstimator { HeuristicEstimator({double calibration = 1.0}); }

/// The pure fold of section 2.9. Legacy logs are supported.
class ConversationView {
  ConversationView.fold(List<Json> events);
  List<ModelMessage> messages({required String adapter, ContinuationStore? continuations});
  List<HistoryUnit> get units;
  Json? get latestCompaction;
  Set<String> get elided; // toolCallIds
}

class HistoryUnit {
  final String kind; // 'user' | 'step' | 'summary'
  final int firstSequence, lastSequence;
  final int estimatedTokens;
}

sealed class ContextPlan {}
final class Fits extends ContextPlan {}
final class Elide extends ContextPlan { final List<String> toolCallIds; }
final class Compact extends ContextPlan {
  final int toSequence;
  final List<int> preserved, preservedOverflow;
  final Json taskState;
}
final class Overflow extends ContextPlan { final Json detail; }

class ContextPlanner {
  const ContextPlanner();
  ContextPlan plan(ConversationView view, ModelRequest draft, TokenEstimate estimate, ContextConfig config);
}

const compactionPromptVersion = 1;
const compactionInstructions = '...'; // the exact text of section 5.5
Json parseSummary(String reply, {required int maxBytes}); // throws FormatException
Json mechanicalSummary(List<Json> events, int toSequence, {required int maxBytes});
String renderSummary(Json compactionCommitted, List<Json> events); // section 5.5 step 6
Json taskState(List<Json> events, int toSequence);

/// The history_search tool (section 5.7) over committed events.
Tool historySearchTool(List<Json> Function() committedEvents);
```

### 8.6 `lib/budget.dart` (new, pure)

```dart
class Money {
  final int micros;
  final String currency;
  Money operator +(Money other); // same currency only
}

class PriceTable {
  static PriceTable parse(Json json); // FormatException on bad input
  String get sha256;
  Money? cost(String family, String model, Usage usage);
  Json entriesFor(Iterable<String> keys);
}

class RunConstraints {
  final int? maxTurns, tokenBudget, stallRepeat;
  final Money? costBudget;
  final DateTime? deadline; // UTC
  bool get isEmpty; // true: no constraintsDeclared event
  Json toJson();
}

enum Bound { hard, estimate }

class BudgetClaim {
  final String purpose, attemptId;
  final int tokens;
  final Money? cost;
  final Bound bound;
}

sealed class ReserveResult {}
final class Reserved extends ReserveResult { final String reservationId; final BudgetClaim claim; }
final class Insufficient extends ReserveResult {
  final String scope, dimension; // 'tokens' | 'cost'
  final num shortfall;
}

class LedgerSnapshot {
  final Json limits, settled, reserved, remaining;
  final Bound bound;
  Json toJson();
}

abstract interface class BudgetLedger {
  List<String> get scopes; // e.g. ['turn:<runId>', 'session:<sessionId>']
  LedgerSnapshot get snapshot;
  ReserveResult reserve(BudgetClaim claim);
  Json settle(String reservationId, Usage actual, Money? cost); // {actual, overrun}
  void release(String reservationId, String reason);
  void extend(String scope, {int? tokens, Money? cost, DateTime? deadline});
}

/// Folds limits and ledger events, and emits new ledger events through [emit].
class EventLedger implements BudgetLedger {
  EventLedger.fold(List<String> scopes, Iterable<Json> events, void Function(String, Json) emit);
}
class MemoryLedger implements BudgetLedger {} // for library hosts and tests

class StallDetector {
  StallDetector(int repeat);
  bool observe(String name, Json arguments, Json result); // true when stalled
}

abstract interface class Clock {
  DateTime now(); // UTC wall clock (deadlines, expiry)
  Stopwatch stopwatch(); // monotonic (timeouts, retries)
}
class SystemClock implements Clock { const SystemClock({Duration offset = Duration.zero}); }
```

### 8.7 `lib/runtime.dart` (additive)

`Run` keeps every existing parameter and behavior. `model` becomes optional,
and exactly one of `model` and `client` must be given. Otherwise the
constructor throws `ArgumentError`.

```dart
abstract interface class ReadableLog implements EventLog {
  List<Json> get events; // every committed event, including those appended by others
}
// MemoryLog and SessionWriter implement it.

class LongRunOptions {
  final String? instructions;
  final InputChannel? inputs;
  final QuestionResponder? ask; // null: questions pause
  final ContextConfig? context; // null: the adapter defaults
  final TokenEstimator? estimator;
  final RunConstraints constraints;
  final BudgetLedger? ledger;
  final RetryPolicy retry;
  final ContinuationStore? continuations;
  final DeltaLogging deltas; // off | coalesced (default)
  final void Function(Json ephemeral)? onEphemeral; // --show-deltas
  final Clock clock;
  final Duration streamIdleTimeout;
}

Run({
  // ...existing parameters, unchanged...
  Model? model,
  ModelClient? client,
  LongRunOptions long = const LongRunOptions(),
});

// Statuses: 'completed' | 'failed' | 'cancelled' | 'incomplete' | 'paused'.
Future<String> execute(String message, {String? runId, HostInput? input});
/// Continues a paused turn (section 6.6). Requires client and a ReadableLog
/// whose latest record for runId is runPaused.
Future<String> resume(String runId, {String? requestId, Json extensions = const {}});
```

The milestone 3 per-call body moves into one private method that both paths
use. The streaming loop lives in `lib/stream_loop.dart` (pure), so the legacy
loop in `runtime.dart` stays recognizable and its event identity tests (E4)
guard the refactor. With `client`, every request is built from
`ConversationView.fold(log.events)` (rule R1), never from an in-memory history.
The tools `ask_user` and `history_search` are supplied by the host like any
other tool. `Run` handles `resourceKind: question` calls through `long.ask`.

### 8.8 `lib/durable.dart` (additive)

```dart
class LongTaskOptions {
  final ModelClient? client; // null: the legacy model passed to submit
  final LongRunOptions run;
  final bool askUser, historySearch; // tool toggles, default true
  final bool drainQueue; // default true
}

// New members of DurableSession. Existing members keep their signatures;
// submit gains one named parameter.
class DurableSession {
  Future<TurnOutcome> submit(/* existing parameters */ {LongTaskOptions? long});
  Future<TurnOutcome> resume(String requestId, ModelClient client, LongTaskOptions long,
      {Json extensions = const {}});
  Future<Json> steer(String requestId, String text, {bool interrupt = false});
  Future<Json> enqueue(String requestId, String text);
  Future<Json> inject(String requestId, String text, {required String source,
      InputVisibility visibility = InputVisibility.model, bool pinned = false});
  Future<Json> answer(String requestId, String questionId, QuestionResponse response);
  Future<Json> discardInput(String requestId, String inputId);
  Future<Json> declareSessionBudget(String requestId, {int? tokens, Money? cost});
}
```

`TurnOutcome` gains `pauseReason`. `_code` adds: `paused` with reason
`awaitingAnswer` gives 8, any other `paused` gives 7. The control poller
handles `steer-*`, `input-*` and `answer-*` files with the claim protocol of
section 4.4. After a completed turn, `submit` drains pending queued inputs and
promoted steers in order, each as a new turn under the same lock.

### 8.9 Composition root (`example/providers.dart`, new)

```dart
import 'package:flutter_agent_harness/providers/openai/chat.dart'; // adapter:openai
import 'package:flutter_agent_harness/providers/openai/responses.dart'; // adapter:openai
import 'package:flutter_agent_harness/providers/anthropic.dart'; // adapter:anthropic
import 'package:flutter_agent_harness/providers/gemini.dart'; // adapter:gemini

typedef ClientFactory = ModelClient Function(Map<String, String>, HttpTransport, ProviderOptions);

final providers = <String, ClientFactory>{
  'openai': OpenAiChatClient.environment, // adapter:openai
  'openai-responses': OpenAiResponsesClient.environment, // adapter:openai
  'anthropic': AnthropicClient.environment, // adapter:anthropic
  'gemini': GeminiClient.environment, // adapter:gemini
};
```

This is the only file outside `lib/providers/` and the adapters' tests that
names an adapter. Every such line carries the `// adapter:<module>` marker that
the isolation check uses (section 13.3). An unknown `--provider` exits 1 with
`Choose --provider from: <registered names>`.

## 9. CLI surface (`example/harness.dart`)

### 9.1 Parsing

`inputs`, `budget` and `compaction` join `rules` and `policy` as commands with a
sub-action. New value options: `--stream`, `--delta-log`, `--on-question`,
`--question-timeout`, `--disable-tool`, `--context-window`,
`--max-output-tokens`, `--token-count`, `--token-budget`, `--cost-budget`,
`--price-table`, `--time-limit`, `--deadline`, `--extend`, `--stall-repeat`,
`--stream-idle-timeout`, `--instructions-file`, `--text`, `--source`,
`--visibility`, `--question`, `--choice`, `--input`, `--compaction`,
`--add-tokens`, `--add-cost`, `--tokens`, `--cost`. New flags: `--steer`,
`--interrupt`, `--queue`, `--wait`, `--show-deltas`, `--pin`, `--decline`,
`--resume`, `--mechanical`. Durations accept `<n>ms`, `<n>s`, `<n>m` and
`<n>h`. Times must be ISO-8601 with `Z` or an offset. A naive local time exits 1
with `Use an ISO-8601 time with Z or an offset`.

### 9.2 Commands

| Command | Behavior |
| --- | --- |
| `send ... [--model scripted\|scripted-stream\|live] [--provider openai\|openai-responses\|anthropic\|gemini] [--stream on\|off] [--show-deltas] [--delta-log coalesced\|off]` | As in milestone 3. `live` uses the provider's `ModelClient`. `--stream` and `--show-deltas` apply to the streaming path only |
| `send ... --steer [--interrupt]` | Section 4.4. Prints `Steer accepted as input <i> for turn <t>` |
| `send ... --queue [--wait]` | Section 4.4. Prints `Queued request <r> as input <i>`, or runs a normal turn when idle |
| `send ... [--on-question prompt\|pause] [--question-timeout D] [--disable-tool a,b]` | Questions (section 4.5). `--disable-tool` accepts `ask_user` and `history_search` only. Exit 1 for any other name |
| `send ... [--context-window N] [--max-output-tokens N] [--token-count heuristic\|provider] [--instructions-file F]` | Context (section 5) |
| `send ... [--token-budget N] [--cost-budget X --price-table F] [--time-limit D \| --deadline T] [--stall-repeat N] [--stream-idle-timeout D]` | Constraints (section 6) |
| `resume --store S --id X [--turn T] [--request-id r] [--add-tokens N] [--add-cost X] [--extend D \| --deadline T \| --time-limit D] [--context-window N] [--model ... --provider ...]` | Section 6.6 |
| `questions --store S --id X [--all]` | One JSON line per pending question (`--all`: every question with its outcome) |
| `answer --store S --id X --question Q (--choice a[,b] \| --text T \| --decline) [--request-id r] [--resume [model flags]]` | Sections 4.4 and 4.5 |
| `inject --store S --id X --source L --text T [--visibility model\|host] [--pin] [--request-id r]` | Host context (section 4.1). `--pin` keeps it among preserved messages during compaction |
| `inputs list --store S --id X [--all]` / `inputs discard --store S --id X --input I [--request-id r]` | Pending inputs, or all with outcomes. `discard` records `inputDiscarded{reason: user}` for a pending queue or idle context input |
| `usage --store S --id X [--turn T]` | One JSON line per turn and a session total: usage by purpose and adapter, cost estimates, ledger snapshot, `bound` and `source` labels |
| `budget set --store S --id X [--tokens N] [--cost X --price-table F] [--request-id r]` / `budget show --store S --id X` | Session-scope constraints (U13) and the ledger snapshot |
| `compaction list --store S --id X` / `compaction show --store S --id X --compaction C` | Commits and failures with ranges, methods, preserved sequences, task state and summary |
| `context --store S --id X [--provider P] [--context-window N]` | The plan for the next request: units, estimate components, elided calls, latest compaction and the planned action. Read-only, no model call |
| `compact --store S --id X [--mechanical] [--dry-run] [model flags]` | Manual compaction of an idle session up to the protected tail. Takes the lock |
| `providers` | One JSON line per registered provider: name, adapter id, key variable and whether it is set (never the value), base URL origin, endpoint kind, model, streaming default |
| `show` | Adds `Paused turn <t>: <reason>`, `Pending question <q>: <question>`, `Pending input <i> (<kind>)`, `Interrupted model attempt <a> (<n> characters streamed, discarded)` and `Compaction <c> covers 1-<n> (<method>)` |
| `list` | Adds `pauseReason`, `pendingQuestions` and `pendingInputs` to each line. `status` may be `paused` |

### 9.3 Demo commands (POSIX, for the README)

```sh
d=$(mktemp -d); cp -R test/fixtures/phase4 "$d/work"
h() { dart run example/harness.dart "$@"; }
id=$(h new --store "$d/store" --workspace "$d/work")
turn() { h send --store "$d/store" --id "$id" --model scripted-stream "$@"; }

HARNESS_TEST_STEP_DELAY_MS=200 turn --show-deltas --message 'work 8 on note.txt' &
sleep 1
h send --store "$d/store" --id "$id" --steer --message 'focus on line 1'
h send --store "$d/store" --id "$id" --queue --message 'ask Proceed? options yes|no'
wait                                                       # exit 8: the question waits
h questions --store "$d/store" --id "$id"
q=$(h questions --store "$d/store" --id "$id" | sed -n 's/.*"questionId":"\([0-9a-f]*\)".*/\1/p')
h answer --store "$d/store" --id "$id" --question "$q" --choice yes
h resume --store "$d/store" --id "$id" --model scripted-stream

turn --tier semi_auto --token-budget 9000 --message 'append 4 to log.txt' || test "$?" -eq 7   # paused
h usage --store "$d/store" --id "$id"
h resume --store "$d/store" --id "$id" --model scripted-stream --add-tokens 20000

dart run tool/make_big_fixture.dart "$d/work/big.txt"
turn --context-window 16000 --max-output-tokens 2000 --message 'bulk big.txt 30'
h compaction list --store "$d/store" --id "$id"
turn --context-window 16000 --max-output-tokens 2000 --message 'recall focus on line 1'
h context --store "$d/store" --id "$id" --context-window 16000

# Live providers (each needs its own key; the base URL variables are optional):
h providers
h send --store "$d/store" --id "$id" --model live --provider anthropic --decision approve \
  --message 'In note.txt, replace the word ready with done using edit_file.'
```

## 10. Cross-platform considerations

| Concern | Linux | macOS | Windows |
| --- | --- | --- | --- |
| HTTP and TLS | `dart:io` `HttpClient` with system roots | Same | Same |
| Proxies | Not used, unchanged from milestone 1 (**Open**) | Same | Same |
| SSE line endings | CR, LF and CRLF accepted, split anywhere across chunks | Same | Same |
| Cancelling a stream | `HttpClient.close(force: true)` closes the socket. The mock server must see the close within 1 s (S11) | Same | Same, asserted in CI |
| Cancel sources | SIGINT, SIGTERM, `cancel` | Same | `cancel` only (milestone 2) |
| Pause, resume and answer | Lock-based, no signals | Same | Same |
| Control-file claims | `rename` of the same source; the loser gets `ENOENT` | Same | `MoveFile` of the same source; the loser gets "file not found" |
| Timers | Monotonic `Stopwatch` for timeouts, retries and idle detection; UTC wall clock for deadlines and expiry | Same | Same |
| Sleep or hibernation | A deadline that passes during sleep is detected at the next check after wake. Monotonic timers may not advance during sleep, which only delays retries | Same | Same |
| Console output | UTF-8 JSON lines. Streamed text may contain any Unicode | Same | Tests decode child output with `utf8` explicitly. The CLI does not change the console code page |
| Path lengths | `continuations/<32 hex>.json` and hex control-file names stay short | Same | Same, under `MAX_PATH` for typical temp directories |
| Process tests | Run | Run | Run. Steps that send SIGINT use `cancel`, as in milestones 2 and 3 |

## 11. Edge cases and failure paths

| Area | Case | Required behavior |
| --- | --- | --- |
| Stream | Disconnect mid-text | S2. No partial text anywhere in the view |
| Stream | Disconnect inside tool arguments | S3. Nothing proposed, nothing executed |
| Stream | Completed reply with invalid argument JSON | S4. Rejected result, pair intact, no execution |
| Stream | A provider repeats a call index or emits events after the terminal | S16 `protocol` |
| Stream | A multi-byte UTF-8 character split across chunks | Decoded correctly (SSE decoder test) |
| Stream | Invalid UTF-8 in a stream | `protocol`, retried once |
| Stream | Keep-alive comments only, longer than the idle timeout | Comments and Anthropic `ping` events reset the idle timer. A stream that sends only keep-alives for longer than 10 minutes in total is `stalled` |
| Stream | The provider closes cleanly after `finish_reason` without `[DONE]` (Chat) | Accepted (3.2) |
| Stream | Duplicate `call_id` within one reply | `protocol` |
| Stream | Two replies' provider ids collide across steps | Harmless: runtime ids are unique, and provider ids are only matched within one request |
| Retry | Cancellation during a retry wait | The wait ends at once. `runFinished{cancelled}` |
| Retry | A deadline during a retry wait | Pause with `deadline` |
| Retry | A 429 response with both `Retry-After` and reset headers | The larger value is the lower bound |
| Provider | The model id does not exist | `notFound`, fail, exit 1 |
| Provider | The provider changes between turns | Allowed. Continuations are dropped and counted (P6) |
| Provider | A gateway accepts `stream: true` but returns a JSON body | `content-type` decides: a JSON body is parsed in non-streaming mode |
| Provider | A response larger than 32 MiB | `protocol` (non-streaming bodies are bounded) |
| Inputs | Steer to a turn that ended between check and write | Section 4.4 step 6 |
| Inputs | A queue file found after the last turn but before unlock | Section 4.4 step 7 |
| Inputs | Context injected while paused | Recorded under the lock and applied at the next B1 after resume |
| Inputs | Steer while the turn waits at an approval prompt | Recorded at once. Applied at the next B1 after the call finishes |
| Questions | Expired `ask_user` | Q8, Q9 |
| Questions | Late answer after cancel | Q10 |
| Questions | Answer and cancel race | Q11 |
| Questions | An answer to a question of an older turn | `Question Q is closed: <reason>`, exit 1 |
| Questions | Clock offset makes `expiresAt` already past when asked | The question closes as `expired` at once, and the model receives `expired` |
| Context | Compaction failure | 5.6 mechanical fallback, then `contextOverflow` pause |
| Context | One tool result larger than the window | Elided with a head (5.4). If the tail still does not fit, pause |
| Context | The summary model returns tool calls | Treated as an invalid summary (5.5 step 5) |
| Context | A preserved user message alone exceeds 20% of `usable` | Replaced by its reference and listed in `pinnedOverflow`. The full text stays searchable |
| Context | `--context-window` lowered on a later turn | The plan uses the new value. Earlier compactions stay valid, because every compaction is a prefix |
| Context | A legacy log with no streaming events | `ConversationView` uses the milestone 2 grouping. Compaction works on its units |
| Budget | Exhaustion mid-write | U10. The write completes and is recorded. The pause follows at the next boundary |
| Budget | Exhaustion mid-stream | The attempt completes (tokens cannot be refunded). Settlement records the overrun. Pause at B2 or the next B1 |
| Budget | A deadline in the past at `send` | Exit 1 with `Deadline already passed` before `runStarted` |
| Budget | Mixed currencies | `budget set --cost` with another currency than the price table exits 1 |
| Budget | Usage unknown for an attempt | Estimated, labeled `estimated` (2.6) |
| Budget | Crash with an open reservation | U17 |
| Resume | `resume` of a turn whose workspace has an unknown effect in a sibling session | Exit 5, as `send` (milestone 2 D6) |
| Resume | The approval of a paused call | Never reused (6.6) |
| Resume | A queued input waiting behind a paused turn | Runs after the resumed turn completes (I9) |
| Compatibility | A milestone 3 session resumed with a streaming provider | No milestone 3 turn is paused, so `resume` exits 1. `send` works (E6) |

## 12. Scripted model grammar

`example/scripted_agent.dart` keeps every milestone 2 and 3 form byte for byte.
New forms are matched after the existing ones and are available in both
`scripted` and `scripted-stream` modes. Only `scripted-stream` emits deltas,
usage and the streaming events.

- `work <n> on <path>`: n model steps, each calling `read_file {path}`. Then the
  answer is `Worked <n> steps`, followed by `; steered: <text>` when the request
  contains an applied steer (the last one).
- `append <n> to <path>`: n steps. Step k calls `read_file`, then `edit_file`
  with legacy `content` = the current content plus `line <k>\n` and the
  recorded version. Answer `Appended <n> lines`. On resume, the model reads the
  history, counts the successful edits and continues with the next k.
- `ask <question> options <a>|<b>[|...] [timeout <seconds>]`: calls `ask_user`.
  Without `options`, free text is allowed. Answer `Answer: <choice ids or
  text>`, or `Question <status>` for `declined`, `expired` and `cancelled`.
- `bulk <path> <n>`: n steps, each calling `read_file {path}` on the large
  fixture. Answer `Read <n> times`.
- `recall <phrase>`: calls `history_search {query: phrase}`. Answer
  `Found at sequence <s>` for the oldest match, or `Not found`.
- `repeat`: calls `read_file {path: note.txt}` forever, for stall tests.

`scripted-stream` usage: `inputTokens` = the heuristic estimate of the request
with calibration 1.0, `outputTokens` = `ceil(bytes of text and arguments / 3)`,
`source: provider`, adapter id `scripted-stream`, `contextWindow` 128000. Its
compaction summary is a deterministic valid JSON object built from the request,
unless a `summaryError` or `summaryInvalid` fault is set. Its price key is
`scripted/scripted-stream`.

## 13. Tests and verification

### 13.1 Test files

| File | Covers |
| --- | --- |
| `test/phase4_acceptance_test.dart` | L1 |
| `test/wire_openai_chat_test.dart` | W1 for `openai` (stream on and off), P1 to P11 for Chat |
| `test/wire_openai_responses_test.dart` | W1, P1 to P10, P14, P15 |
| `test/wire_anthropic_test.dart` | W1, P1 to P10, P12 |
| `test/wire_gemini_test.dart` | W1, P1 to P10, P12, P13 |
| `test/stream_contract_test.dart` | S1 to S18 with the fake client, `ResponseAssembler`, `RetryPolicy`, `validatePairs`, `schemaErrors` |
| `test/sse_test.dart` | The SSE decoder: endings, BOM, comments, split chunks, size limit |
| `test/inputs_test.dart` | I1 to I15 |
| `test/questions_test.dart` | Q1 to Q16 |
| `test/context_test.dart` | CX1 to CX16, estimator calibration, unit and tail selection, the summary parser, the mechanical summary |
| `test/budget_test.dart` | U1 to U19, the ledger and bounds, price tables |
| `test/phase4_recovery_test.dart` | Section 7.4 with the crash hooks |
| `test/phase4_compat_test.dart` | E1 to E9, including the golden event identity of `--model scripted` against milestone 3 scenarios |
| `test/long_session_test.dart` | Section 13.4 |
| `test/adapter_imports_test.dart` | The import rules of section 13.3 (fast, always runs) |
| `test/readme_phase4_commands_test.dart` | The README commands of section 9.3, verbatim (POSIX only) |
| `test/adapter_isolation_test.dart` (tag `isolation`) | Section 13.3 |
| `test/live_openai_chat_stream_test.dart`, `test/live_openai_responses_test.dart`, `test/live_anthropic_test.dart`, `test/live_gemini_test.dart` (tag `live`) | Section 13.5 |
| `test/support/mock_provider_server.dart`, `test/support/wire_parity.dart`, `test/support/fake_client.dart` | Shared, adapter-agnostic helpers |
| Existing files | Unmodified (E2) |

`dart_test.yaml` gains the tag `isolation`. `tool/adapters.json` and
`tool/make_big_fixture.dart` are new.

### 13.2 Offline checklist (the release gate)

- [ ] `dart pub get --enforce-lockfile`. No new dependencies.
- [ ] `dart format --output=none --set-exit-if-changed .`
- [ ] `dart analyze --fatal-infos`
- [ ] `dart test -x isolation` on Linux, macOS and Windows, with `live` tests
      skipped when their key is absent.
- [ ] W1 passes for every adapter and both `openai` stream modes, against the
      same golden projection.
- [ ] L1 passes on all three platforms.
- [ ] Every milestone 1 to 3 test file is unmodified (`git diff main --
      test/` shows added files only), and `example/demo.dart` and
      `lib/openai.dart` are byte-identical.
- [ ] The fake key never appears under the store, in continuations, or in
      stdout or stderr (W1.5, P7).
- [ ] No request in any test contains text from an attempt without
      `modelResponded` (an assertion in the mock server helper).
- [ ] Every captured request passes `validatePairs`.
- [ ] `events.jsonl` sequences are gapless after the race tests (I13, Q11).
- [ ] `dart test -t isolation` passes on Linux (a separate CI job).

### 13.3 Adapter isolation

Import rules, checked by `test/adapter_imports_test.dart` on every run:

1. A file under `lib/providers/<module>/` or `lib/providers/<module>.dart`
   imports only `dart:` libraries other than `dart:io`, `package:crypto`, and
   `package:flutter_agent_harness/` libraries outside `lib/providers/`, plus
   files of its own module.
2. No library outside `lib/providers/` imports anything under it.
3. Outside `lib/`, only `example/providers.dart` and the files listed for a
   module in `tool/adapters.json` import an adapter, and every such import
   line and every registry line carries the `// adapter:<module>` marker.

`tool/adapters.json`:

```json
{
  "openai": {"paths": ["lib/providers/openai/", "test/wire_openai_chat_test.dart", "test/wire_openai_responses_test.dart", "test/live_openai_chat_stream_test.dart", "test/live_openai_responses_test.dart", "test/fixtures/phase4/requests/openai-chat.json", "test/fixtures/phase4/requests/openai-responses.json", "test/fixtures/phase4/tools/openai-chat.json", "test/fixtures/phase4/tools/openai-responses.json"]},
  "anthropic": {"paths": ["lib/providers/anthropic.dart", "test/wire_anthropic_test.dart", "test/live_anthropic_test.dart", "test/fixtures/phase4/requests/anthropic.json", "test/fixtures/phase4/tools/anthropic.json"]},
  "gemini": {"paths": ["lib/providers/gemini.dart", "test/wire_gemini_test.dart", "test/live_gemini_test.dart", "test/fixtures/phase4/requests/gemini.json", "test/fixtures/phase4/tools/gemini.json"]}
}
```

`test/adapter_isolation_test.dart`, for each module in turn:

1. Copy the files from `git ls-files` into a temporary directory.
2. Delete the module's `paths`, and delete every line containing
   `// adapter:<module>` in `example/` and `test/`.
3. Run `dart pub get --offline --enforce-lockfile`,
   `dart analyze --fatal-infos`, and `dart test -x live -x isolation` in the
   copy.
4. Assert that all three exit 0, and that `$H providers` in the copy lists
   exactly the remaining providers.

The legacy `lib/openai.dart` and `test/provider_test.dart` are milestone 1
artifacts outside the `openai` module. They depend on no adapter and stay in
the copy.

### 13.4 Long-session verification

`test/long_session_test.dart` (offline, `scripted-stream`, at most 90 s):

1. `work 200 on note.txt` with `--context-window 9000 --max-output-tokens 1000`,
   which forces at least three compactions.
2. Cancel from a second process during step 120 while a delta streams. Assert
   exit 3 and the S11 records.
3. Reopen with `show` and `events`. Assert byte identity and gapless sequences.
4. `send --message 'recall work 200'`: the first prompt is found inside the
   oldest compacted range.
5. `send --token-budget <small> --message 'work 20 on note.txt'` pauses with
   exit 7. A new process resumes with `--add-tokens`.
6. For every captured request: `validatePairs` passes, the estimate is at most
   `usable`, the first preserved user message is present verbatim, and no
   aborted text is present.
7. Rebuild the next request in a fresh process and compare it byte for byte
   with the request built in the original process (CX14).

### 13.5 Live provider verification

Each live test is tagged `live`, skips with `<KEY> is absent` when its key is
not set, and has a 10-minute timeout. Assertions tolerate model variation, as
in milestone 3.

| File | Key | Scenario |
| --- | --- | --- |
| `test/live_openai_chat_stream_test.dart` | `OPENAI_API_KEY` | W1's task with `--provider openai --stream on`, then a follow-up `report` turn |
| `test/live_openai_responses_test.dart` | `OPENAI_API_KEY` | The same with `--provider openai-responses`. If the endpoint answers 404 or 405 for `/responses`, the test is marked skipped with `Endpoint does not implement the Responses API` and recorded as not verified |
| `test/live_anthropic_test.dart` | `ANTHROPIC_API_KEY` | The same with `--provider anthropic` |
| `test/live_gemini_test.dart` | `GEMINI_API_KEY` | The same with `--provider gemini` |

Each live file asserts, for its provider:

1. Exit 0 and `note.txt` = `Status: ready\n`. At least one `edit_file` with
   `status: ok`. Every proposed call has well-formed arguments.
2. Streaming: at least one `modelOutputDelta`. Each `modelResponded` has
   `usage.source: provider` with a positive `inputTokens`.
3. The follow-up turn answers from history and contains no new `toolStarted`
   for a write.
4. Budget: `send --token-budget <usage of turn 1 + 500> --message 'Read note.txt
   twice, one read_file call at a time, then report.'` pauses with exit 7
   before a model request, and `resume --add-tokens 50000` completes.
5. Compaction: a turn with `--context-window 16000 --max-output-tokens 2000` on
   a session that holds `big.txt` reads commits a compaction with `method: model` (or records a
   `compactionFailed` with a mechanical fallback, which the test reports as a
   warning) and completes.
6. The test prints one line
   `{"liveVerification": {"adapter", "endpointKind", "origin", "model", "stream", "platform", "date", "result"}}`.

Rules for recording:

- **Native and gateway are separate rows.** `endpointKind` is `native` only
  when the base URL origin is the default of table 3.1. A pass through a
  gateway (for example the milestone 3 `coding/auto` gateway on
  `OPENAI_BASE_URL`) verifies that gateway only, and never marks the native
  row as verified.
- **Missing keys.** A skipped live test is recorded as `Not run (no key)`. It
  is never described as passing. The status line at the top of this document
  is updated in the implementation pull request to name every row that was not
  verified, as milestone 1 did ("credentialed provider verification is
  pending").
- The implementation pull request description contains this table, with one row
  per adapter and endpoint kind that was run, and the pasted
  `liveVerification` lines:

  | Adapter | Endpoint kind | Origin | Model | Stream | Platform | Date | Result |
  | --- | --- | --- | --- | --- | --- | --- | --- |
  | `openai-chat` | gateway | `https://<gateway>` | `coding/auto` | on | linux | | |
  | `openai-chat` | native | `https://api.openai.com` | | on | | | |
  | `openai-responses` | native | `https://api.openai.com` | | on | | | |
  | `anthropic` | native | `https://api.anthropic.com` | | on | | | |
  | `gemini` | native | `https://generativelanguage.googleapis.com` | | on | | | |

## 14. Delivery order inside the single pull request

Each step is a commit that starts from a failing test. W1 and L1 are committed
first with `skip: 'phase 4 in progress'`, and the skip is removed in the final
steps. The intermediate steps keep CI green with their own tests.

1. W1 and L1 acceptance tests (skipped), fixtures, the mock server, the golden
   projection, and `tool/make_big_fixture.dart`.
2. `lib/model.dart` types, `ResponseAssembler`, `RetryPolicy`,
   `validatePairs`, `schemaErrors`, `lib/sse.dart`, `lib/http_transport.dart`
   and `lib/http_io.dart` (S-rows with the fake client).
3. The streaming loop in `Run` (`client:`), `ConversationView`, the new
   `modelRequested` and `modelResponded` fields, delta logging, the continuation
   store, and `--model scripted-stream`. E3 and E4 identity tests guard the
   refactor.
4. `OpenAiChatClient` with stream on and off, P11 byte identity, and the CLI
   switch of `--provider openai` to the neutral path (E7). W1 for `openai`.
5. `OpenAiResponsesClient`. W1.
6. `AnthropicClient`. W1.
7. `GeminiClient`. W1.
8. `example/providers.dart`, `tool/adapters.json`, the import-rule test and the
   isolation test.
9. Inputs: steer, queue, context, the control-file claim protocol, and
   `inputs` and `inject` (I-rows).
10. Pause and resume core (`runPaused`, `runResumed`, `resume`), then
    `ask_user`, `questions` and `answer` (Q-rows).
11. Usage, constraints, the ledger, price tables, deadlines and stall
    detection, plus `usage` and `budget` (U-rows).
12. Context estimation, elision, compaction, the recovery ladder,
    `history_search`, and `context`, `compaction` and `compact` (CX-rows).
13. Recovery additions and crash hooks (section 7.4), and the long-session
    test.
14. README section "Native providers and long-running tasks" with the
    commands of section 9.3, run verbatim by the new
    `test/readme_phase4_commands_test.dart` (POSIX only; the existing README test
    stays unmodified, E2). Unskip W1 and L1.
15. Live tests (tag `live`), and the recorded verification table in the pull
    request.

## 15. Out of scope, named limits and open decisions

Out of scope and named limits:

- Multi-agent orchestration, shared budgets across agents, and parent ledgers
  (milestone 5). Only the ledger interface and scope strings are prepared.
- Provider-hosted tools, multimodal input and output, structured output modes,
  and `n > 1` sampling.
- Explicit prompt-cache control (for example Anthropic `cache_control`).
  Cached tokens are reported when the provider reports them.
- Server-side conversation state (`previous_response_id`, the conversations
  API, Gemini cached contents).
- Exact token counting for OpenAI. The heuristic with calibration is used.
- Interrupting a running tool with a steer, or with a deadline. Deadlines clamp
  `run_command` timeouts instead.
- Resuming a turn that crashed instead of pausing. It is closed as interrupted
  (milestone 2). Only `runPaused` makes a turn resumable.
- Rewriting or truncating `events.jsonl`. Compaction is a view.
- Unicode normalization in `history_search` matching.
- HTTP proxies (**Open** below).
- Flutter bindings and a network transport for clients.

Open decisions:

| Topic | Question | Proposed default |
| --- | --- | --- |
| Default Anthropic model | Which id for `ANTHROPIC_MODEL` when unset? | `claude-sonnet-5-5`; confirm against the provider's model list at implementation time |
| Default Gemini model | Which id for `GEMINI_MODEL` when unset? | `gemini-2.5-flash`; confirm the current stable id at implementation time |
| Gemini schemas | `parameters` (OpenAPI subset) or `parametersJsonSchema` (full JSON Schema)? | `parameters` with the translation of 3.7, because it works on more endpoints. Revisit after the live run |
| Proxies | Honor `HTTPS_PROXY` and `NO_PROXY`? | No, unchanged from milestone 1. A later flag can opt in |
| `openai` streaming default | Turn `--stream on` into the default for `openai`? | Not in this milestone (E7). Revisit after gateways are verified |
| Provider token counting | Use counting endpoints by default? | No. `--token-count provider` opts in |
| Delta log default | `coalesced` or `off`? | `coalesced`, so second clients can watch streams |
| Queue after failure | Discard (as specified) or hold for confirmation? | Discard with a recorded reason (I8). Users resend from `inputs list --all` |
| Live tests in CI | Run with secrets? | Manual, recorded in the pull request, as in milestones 1 to 3 |
