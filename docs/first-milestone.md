# First Milestone Design

Status: first CLI milestone implemented; credentialed provider verification is pending. This document refines the
"First milestone" and "CLI demo acceptance" sections of the README into
acceptance scenarios, component boundaries, and proposed command contracts.
Items marked **Open** are product choices that still need a decision; do not
settle them silently in code.

## 1. Acceptance scenarios

Each scenario is observable from outside the runtime: terminal output, files in
the workspace, or the recorded session. Each one should become a failing test
at a public entry point before any implementation exists.

| ID | Given | When | Then |
| --- | --- | --- | --- |
| S1 Observe | A scripted model that requests `read_file`, then answers | The run executes | The tool result is passed back to the model; the final answer is emitted once; events appear in order |
| S2 Incomplete | A model response that ends without a completed message (stream cut, provider error) | The run executes | No completed answer is emitted; the run ends as failed or incomplete with a reason |
| S3 Explore | A sample workspace | The agent calls `list_dir`, `search_text`, `read_file` | Entries, matching lines with locations, and file content are returned with workspace-relative paths, identical on Linux, macOS and Windows |
| S4 Containment | Paths such as `../x`, an absolute path, or a symlink that resolves outside the workspace | Any file tool is called | The call fails with a rejection result; nothing outside the workspace is read or written |
| S5 Read-only | An agent configured with read-only tools | The model requests a write | The request fails as an unavailable tool; no approval prompt is shown; nothing changes. The agent has no way to add tools to itself |
| S6 Approve | The model proposes an edit with the expected version | The user approves | The diff and prompt are shown before the effect; the file changes once; the result reports the new version |
| S7 Deny | Same proposal | The user denies | The file is byte-identical; the model receives a denial result and can still answer |
| S8 Cancel | Same proposal, pending approval (or approved but not yet started) | The user cancels the run | The file is unchanged; the run ends as cancelled; the tool call is recorded as cancelled, not as failed |
| S9 Conflict | Same proposal, but the file is changed on disk after the proposal | The user approves | The write is refused as a version conflict; the file keeps the external change; the model receives a conflict result |
| S10 Create | The model proposes creating a file that must not exist yet | Approved, or the path appeared meanwhile | Created once, or refused as a conflict without overwriting |
| S11 Replay | A completed session (approved or denied) | The session is reopened | The recorded history is shown again; the model is not called; no tool effect is repeated; file content is unchanged |
| S12 Unresolved | A write whose start was recorded but whose outcome was not (process killed) | The session is reopened | The call is reported as unresolved with its path and expected version; it is not retried automatically |
| S13 Live | Credentials for one real provider | The CLI runs the same task in live mode | The same scenario completes through the same runtime, tools, and approval path as the scripted mode |

## 2. Boundaries

The smallest set of boundaries that makes the scenarios testable. Arrows show
dependency direction; the core depends on nothing host-specific.

```
CLI demo ──► Run (loop) ──► ModelClient (port)      ◄── ScriptedModel, ProviderAdapter
              │   │
              │   └──────► ToolRegistry ──► Tool (port) ◄── file tools ──► Workspace (port)
              │                               │
              ├──────────► ApprovalGate (port) ◄── CLI prompt, test policy
              │
              └──────────► EventLog (port)     ◄── in-memory, file-backed
```

### 2.1 Identifiers

- `SessionId`: one persisted conversation, the unit of replay.
- `RunId`: one agent run inside a session. A host may supply `Run(parentRunId: ...)`. Every event in that run records the parent ID. Root runs and the CLI omit it.
- `ToolCallId`: assigned by the runtime and unique across sessions, not taken
  from the provider. The provider's own call id is stored as metadata so
  results can be mapped back to the provider protocol.
- Events carry `(sessionId, runId, sequence)`, where `sequence` is a
  monotonic, gap-free position within the session.

A future coordinator can refer to another agent's result as
`(runId, toolCallId)` and receive only that result, without merging histories.
Identifier format (UUID, ULID, other) is **Open**; tests must treat ids as
opaque strings.

### 2.2 Model loop (`Run`)

- Input: a session, an agent definition (instructions, tool set, model client),
  and a user message. Output: a stream of events and a terminal status
  (`completed`, `failed`, `cancelled`, `incomplete`).
- Loop: ask the model; for each requested tool call, record it, pass it
  through approval if required, execute, record the result, and return the
  result to the model; stop when the model produces a completed answer.
- Cancellation is a token checked before each model call and before each tool
  effect. Cancellation never interrupts an effect already started.
- Interactive runs have no default turn cap. A host may supply a positive `maxTurns`; consuming the last turn without a final answer ends the run as incomplete.

### 2.3 Model client (provider neutral)

- The core speaks a neutral message model: system/user/assistant messages,
  text parts, tool call requests (name, JSON arguments), tool results, and a
  finish reason that distinguishes `completed` from anything else.
- Tool schemas are described once in a neutral JSON-Schema subset and
  translated by each adapter. The model receives only names and schema data. Executable handles stay with the runtime for approved dispatch.
- `ScriptedModel` returns predetermined responses and fails the test if the
  runtime sends something unexpected. It drives every runtime test and the
  default demo.
- One provider adapter is required for S13. OpenAI, Anthropic and Gemini must
  each be implementable as an adapter without changing the core. Which
  provider ships first is **Open**.
- Streaming of partial text to the UI is optional for the milestone; if
  present, partial text is a distinct event type and never counted as an
  answer (S2).

### 2.4 Event history (`EventLog`)

- Append-only. Every observable fact is an event: run started, model
  requested, model responded, tool call proposed, approval requested,
  approval decided, tool started, tool finished, run finished.
- The log is the source of truth for replay. Clients render from events and do
  not need the model loop.
- Each append is durable before the runtime proceeds past it (in particular,
  `tool started` is durable before a write begins, and `tool finished` before
  the result is given to the model).
- Events are serializable as JSON with an explicit schema version, so a host on
  another device can observe and answer approvals. The storage format beyond
  "JSON events in order" is **Open**.
- Implementations: in-memory (tests) and file-backed (CLI demo).

### 2.5 Workspace and file tools

- `Workspace` resolves workspace-relative paths, rejects anything resolving
  outside the root (including through symlinks), and returns paths with `/`
  separators on every platform. It is the only component that touches the file
  system. The core stays free of `dart:io`, so a workspace can be local or
  reached through a connection, for example a mobile app driving a desktop
  workspace.
- Default read-only tools: `list_dir`, `search_text` (literal text; regex
  support is **Open**), `read_file` (optionally by line range). Each result
  that may be used for a later write includes the file's `version`.
- Write tools: `write_file` (create; requires the path to be absent) and
  `edit_file` (replace content; requires `expectedVersion`). The version is a
  content hash; the algorithm is **Open** but must be stable across platforms.
- Line-ending and encoding handling (preserve vs. normalize, non-UTF-8 files)
  is **Open**; the demo uses UTF-8 text.
- Each tool declares whether it has effects. The agent definition fixes its
  tool set when the run starts (S5).

### 2.6 Approvals

- Every tool that declares effects requires a decision from `ApprovalGate`
  before execution. There is no bypass path in the core.
- The request contains the run id, tool call id, tool name, path, and a
  proposed diff computed from the current file and the proposal.
- Decisions: `approve`, `deny` (with optional reason returned to the model),
  or no decision before cancellation.
- Effect order for a write:
  1. record `approval requested`;
  2. record `approval decided`;
  3. re-check the version (S9, S10);
  4. record `tool started`;
  5. apply the change;
  6. record `tool finished` with the outcome and new version.
- Whether a host may configure standing approvals ("always allow edits in this
  directory") is **Open**; the milestone requires a decision per call.

### 2.7 Restart recovery

- Reopening a session reads its events and rebuilds the view; it never calls
  the model and never executes a tool.
- A tool call with `tool started` but no `tool finished` is reported as
  unresolved (S12). Resolution is a user action outside the milestone; whether
  the runtime can verify the outcome by comparing versions is **Open**.
- A pending approval found on reopen is shown as interrupted, not prompted
  again. Whether a session can continue a run after reopen is **Open**; the
  milestone only requires inspection.

### 2.8 CLI demo

A thin client over the public API: it renders events, answers approvals from
the terminal, and selects the model client. It holds no loop logic, so a
Flutter or remote client can replace it later.

## 3. Proposed demo contract

Command names and flags are proposals to confirm with the first
implementation. All paths are explicit so the demo never touches the checkout.

```sh
# Create a disposable sample workspace and an empty session directory.
dart run example/demo.dart init --workspace <dir> --session <dir>

# Run the sample task. Default model is scripted and needs no credentials.
dart run example/demo.dart run --workspace <dir> --session <dir> \
    [--decision prompt|approve|deny] [--cancel-at-approval] \
    [--model scripted|live --provider <name>]

# Show recorded history without calling the model or tools.
dart run example/demo.dart replay --session <dir>
```

- `--decision prompt` (default) asks on the terminal; `approve`/`deny` answer
  non-interactively for tests and CI.
- `--model live` reads credentials from environment variables named by the
  adapter and fails with a clear message if they are missing. It never
  becomes the default.
- Exit status distinguishes completed, denied-but-completed, cancelled,
  conflict, and error. Exact codes are **Open**.

Sample task: the workspace contains a few small text files, one of which holds
a known marker phrase. The agent is asked to find the phrase and change it.

| Run | Terminal shows | Workspace after |
| --- | --- | --- |
| `run --decision approve` | Files listed and searched, matching line, file read, unified diff, approval prompt and answer, tool result, final answer | Target file contains the new text; other files unchanged |
| `run --decision deny` (fresh workspace) | Same up to the prompt, then denial and a final answer stating nothing was changed | All files byte-identical to `init` |
| `run --cancel-at-approval` | Same up to the prompt, then run cancelled | All files byte-identical |
| `run` with the target edited between proposal and approval (test hook) | Conflict result and final answer | Target holds the external edit only |
| `replay` after any of the above | Same events in the same order, marked as replay | Unchanged by replay |
| `replay` after a kill between `tool started` and `tool finished` (test hook) | History plus an unresolved write with path and expected version | Not modified by replay |
| `run --model live --provider <name>` | Same structure as the approve run | Same outcome as the approve run |

Inspect the workspace after each run, for example with `cat` or `git diff
--no-index` against a fresh `init`.

## 4. Test strategy and release gate

- Write each scenario in section 1 as a failing test first, in the order of
  the README increments: Observe (S1, S2) → Explore (S3–S5) → Change
  (S6–S10) → Recover (S11, S12) → Integrate (S13).
- Runtime tests use `ScriptedModel`, in-memory or temporary-directory
  storage, and need no network or credentials.
- File-tool tests cover path containment and separators on all three desktop
  platforms in CI. Mobile hosts and remote workspaces are not tested in this
  milestone, but nothing in the core may depend on `dart:io`.
- Demo tests run the CLI as a process for the scripted rows of the table above
  and compare terminal output (structure, not exact wording) and files.
- The live provider test is tagged and skipped when credentials are absent.
  Whether CI runs it with secrets is **Open**; it must be run and recorded
  manually before the milestone is declared complete.

Release gate for every increment, all of which must pass:

```sh
dart format --output=none --set-exit-if-changed .
dart analyze --fatal-infos
dart test
```

## 5. Out of scope

Multi-agent orchestration, shell execution, additional tool families, Flutter
widgets and bindings, a remote transport, and permanent approval rules. The
boundaries above are drawn so each can be added without changing event
history or identifiers.

## 6. Open decisions

| Topic | Question |
| --- | --- |
| Package layout | One package, or core and CLI split? Package name? |
| Identifier format | UUID, ULID, or other opaque string? |
| First provider | Which of OpenAI, Anthropic, Gemini ships for S13? |
| Run limits | Time and output-size policies remain open. Hosts may opt into a turn cap. |
| Version hash | Which algorithm? |
| Text handling | Line endings, encodings, binary files |
| `search_text` | Literal only, or also regex and globs? |
| Approvals | Standing approvals; how denial reasons are presented to the model |
| Recovery | Can a reopened session continue a run? Can unresolved writes be auto-checked? |
| Storage | File format and location for persisted sessions |
| CLI exit codes | Exact mapping of outcomes |
| Live tests in CI | Run with secrets, or manual only? |
