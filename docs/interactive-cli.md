# Interactive CLI Design: the `harness` Coding Agent REPL

For current setup and credential behavior, see the [terminal agent guide](../packages/harness_cli/README.md). The design below records the earlier environment-variable workflow.

Status: architecture only. Nothing in this document is implemented yet. The
feature lands as one pull request on top of `main` at `7cbec0e` (milestones 1
to 4, ending with `docs/fourth-milestone.md`). It is built test-first in the
order of section 13, starting from the failing acceptance tests R1 (section
1.2) and C1 (section 1.3).

Scope: a pure Dart, interactive, line-oriented command-line client for the
existing durable runtime. A developer runs `harness` in any project directory
and holds a multi-turn conversation with a coding agent that reads, edits and
runs commands in that directory, with inline approvals, inline questions,
budget top-ups, live model and tier switching, cancellation and resume. Out of
scope: a full-screen terminal UI, line-editing beyond what the terminal's
cooked mode provides, mid-run steering from the REPL (the Phase 4 inbox stays
reachable through `example/harness.dart send --steer`), session-level budgets,
multi-agent orchestration, OS-level sandboxing, Flutter bindings and any new
package dependency.

## 0. Locked product decisions

These come from the product owner. The implementation must not alter them, and
review must reject any change that does.

1. **Location and executable.** The CLI lives in this repository:
   `bin/harness.dart` plus modules under `lib/cli/`, and
   `executables: {harness: harness}` in `pubspec.yaml`. It runs through
   `dart run bin/harness.dart`, `dart pub global activate --source path .`
   followed by `harness`, and `dart compile exe bin/harness.dart`.
   `example/demo.dart`, `example/harness.dart` and every other file under
   `example/` stay byte-for-byte unchanged and keep passing their tests.
2. **Streaming REPL, not a TUI.** Output scrolls naturally in the normal
   screen buffer. No alternate screen, no cursor addressing, no raw mode. It
   works in Linux, macOS and Windows terminals, and output can be selected and
   pasted as plain text. User prompts, streamed assistant text, tool calls
   (name, target path or command, diff preview for edits, short progress for
   `run_command`), the usage summary and errors are visually distinct.
3. **Ctrl+C.** During an active turn, `Ctrl+C` cancels the turn and any
   running command job and returns to the prompt. The session stays usable.
   `Ctrl+C` at an idle prompt, end of input, `/exit` and `/quit` exit cleanly.
4. **User-level configuration.** A JSON config file in the user's config
   directory, overridable with `--config` or `HARNESS_CONFIG`. Sessions and
   persistent workspace rules live in a user data directory outside any
   workspace, overridable with `--store` or `HARNESS_STORE`. Running `harness`
   in a repository never writes into that repository except through approved
   tool calls.
5. **Model profiles without secrets.** A profile names a provider (`openai`,
   `openai-responses`, `anthropic`, `gemini`), a model ID, an optional base
   URL, the **name** of the environment variable that holds the API key,
   streaming on or off, and a default permission tier. The config file never
   holds an API key. No key value ever appears in terminal output, journals,
   config snapshots or error messages.
6. **Quick setup.** `harness init` creates or updates a profile and picks the
   default, interactively or entirely from flags. A new user with an API key in
   the environment is chatting in under 30 seconds. With no config at all,
   `harness` still starts when `OPENAI_API_KEY`, `ANTHROPIC_API_KEY` or
   `GEMINI_API_KEY` is set, and `--model scripted:test` starts an offline,
   deterministic agent. (`--model scripted` is the offline demo, which
   plays pre-written flows and changes nothing.)
7. **Built on the runtime.** Every turn goes through
   `DurableSession.submit`. Approvals, questions, budgets, compaction, rules,
   grants, cancellation and recovery use the Phase 1 to 4 mechanisms and
   journal formats. A session created by `harness` can be inspected with
   `example/harness.dart show`, and vice versa.
8. **Testable boundary.** All terminal, process, environment, clock and file
   location access goes through injected interfaces (section 9). The complete
   REPL, including `Ctrl+C`, approvals and questions, runs in-process under
   `dart test` with a fake terminal and no PTY. Core libraries
   (`lib/runtime.dart`, `lib/durable.dart` and the rest of `lib/` outside
   `lib/cli/`) never import `lib/cli/`.
9. **English only.** All repository artifacts, UI text, help text, code,
   tests and documentation are English.

## Branching from a message

In the full-screen CLI, open a saved session and enter `/branch`. Select a
user message, delivered steering message, or assistant reply. The picker
shows the message sequence so identical text can be distinguished. Confirm
to open a new session with history through the chosen message. Use `/resume`
or `--session ID` to reopen either session independently.

Both sessions use the same workspace. Branching history does not undo changes
to files, even when the branch ends before the edits. The new session starts
without pending input or session-specific approvals. Choose a different point
if a file effect or background command was still open at the selected message.

## Design rules

- **R1. The journal is the truth.** The REPL holds no conversation state of
  its own. Usage, session lists, pauses, rules and status are folded from
  `events.jsonl` and the rule store each time they are shown.
- **R2. One writer.** The REPL never opens a `SessionWriter` while a turn is
  active. Slash commands that write (`/compact now`, `/rules revoke`) are
  accepted only at the idle prompt.
- **R3. Safe by default.** Anything ambiguous at an approval prompt denies.
  End of input denies. Typed-ahead text is discarded before an approval or
  question prompt opens, so a stray line can never approve an effect.
- **R4. Additive core changes only.** If the CLI needs something the core does
  not expose, the change is a new optional parameter or a new public function,
  and every existing test passes unchanged. This design needs none (section
  12 lists what it uses).
- **R5. No new dependencies.** Argument parsing, ANSI styling and path
  resolution are hand-written on top of `dart:io` and `package:path`.
  `pubspec.lock` does not change, so the adapter isolation test's
  `pub get --offline --enforce-lockfile` keeps working.
- **R6. Plain text first.** Every line has a stable ASCII prefix so it reads
  the same with colors off, in a log file, on a legacy Windows console, and in
  test assertions. Color is decoration only.
- **R7. Adapters stay removable.** The CLI's provider registry follows the
  `// adapter:<family>` marker convention, so a checkout without any one
  adapter family still analyzes and passes the offline suite.

## Terms

- **Profile**: a named model configuration in the config file.
- **Active model**: the profile, or ad-hoc provider and model pair, used for
  the next model request. It is REPL state, not config.
- **Workspace**: the directory the agent may read and change. Defaults to the
  current working directory, resolved through symlinks.
- **Store**: the session store directory. Each session is a subdirectory with
  `events.jsonl`. Persistent workspace rules live in `<store>/policy`.
- **Workspace session**: a session whose recorded `workspace` equals the
  current workspace.
- **Turn**: one `submit` call and its `runId`, including any resumes.
- **Idle prompt**: the REPL is waiting for a user message or slash command and
  no turn is active.
- **Type-ahead**: lines the user enters while a turn is active and no prompt
  is open.

## 1. Observable acceptance cases

### 1.0 Fixtures and test doubles

- **`FakeTerminal`** (`test/support/fake_terminal.dart`): implements
  `Terminal` (section 9.1). Input is a script of steps: `line(text)`,
  `eof()`, `interrupt()` and `waitFor(pattern)`. A `waitFor` step blocks the
  script until the accumulated output matches the pattern, then releases the
  next step. Tests never sleep. Output is captured as an ordered list of
  `write` calls (so tests can assert that deltas arrived in separate writes
  before the turn ended) and as one plain string.
- **`FakeHost`**: a `HostPlatform` with a chosen `os` (`linux`, `macos`,
  `windows`), an environment map, a home directory, a temp workspace and temp
  store, and a fixed clock.
- **`ScriptedClient`** (`lib/cli/scripted_client.dart`): the offline model
  behind `--model scripted:test`, specified in section 8. Tests can pass a
  `Completer` gate to hold it mid-stream.
- **Mock provider server**: the Phase 4 wire fixtures and local HTTP server in
  `test/support/` drive real adapters for the secret-redaction and
  non-streaming cases.
- **Process tests**: spawn `dart run bin/harness.dart` (or the compiled
  executable) with piped stdin and `HARNESS_CONFIG`, `HARNESS_STORE` and a
  temp workspace. POSIX-only cases send `SIGINT` with `Process.kill`.

Every in-process test constructs `Harness(host).run(args)` (section 9.2) and
asserts on the returned exit code, the fake terminal output, the workspace
files and the session journal.

### 1.1 Scenario index

| ID | Journey | Driver |
| --- | --- | --- |
| C1 | First-time `harness init`, interactive | in-process |
| C2 | `harness init` from flags only | in-process + process |
| C3 | `init` rejects a secret typed where a variable name belongs | in-process |
| C4 | `init` on an existing profile needs confirmation or `--force` | in-process |
| C5 | Config and store paths per OS and override order | unit |
| C6 | Zero-config start from a standard API key variable | in-process |
| C7 | No config, no key: actionable error, exit 1 | in-process |
| C8 | A plaintext `apiKey` field in config is rejected | unit |
| C9 | `/config` and `harness config show` redact | in-process |
| L1 | Launch in a project: banner, lazy session creation | in-process |
| L2 | Store inside the workspace: clear error | in-process |
| L3 | `--resume` picks the latest workspace session | in-process |
| L4 | `--session <id>` resumes a specific session | in-process |
| L5 | Launch hint for a paused or interrupted turn | in-process |
| L6 | Launch with an unresolved effect: guidance and `/resolve` | in-process |
| R1 | Multi-turn streaming conversation with usage summary | in-process |
| R2 | Non-streaming profile prints the answer once | in-process (mock server) |
| R3 | Partial stream then retry: discarded-text marker | in-process |
| A1 | Approve an edit once, with diff preview | in-process |
| A2 | Deny an edit | in-process |
| A3 | Session grant: second edit of the path is not prompted | in-process |
| A4 | Workspace rule persists across sessions and restart, then revoke | in-process + process |
| A5 | Unbounded resource: `s` and `a` are not offered | in-process |
| A6 | Type-ahead is discarded before an approval prompt | in-process |
| A7 | End of input at an approval prompt denies | in-process |
| A8 | `[d]` shows the full diff, then the prompt repeats | in-process |
| Q1 | `ask_user` with options, answered by number | in-process |
| Q2 | `ask_user` free text | in-process |
| Q3 | `ask_user` declined | in-process |
| Q4 | `Ctrl+C` at a question cancels the turn | in-process |
| B1 | Token budget pause, top up, resume to completion | in-process |
| B2 | Budget pause, stop | in-process |
| B3 | Provider unavailable pause, retry | in-process |
| B4 | Pause left open, restart with `--resume`, top up | process |
| M1 | `/model` lists and switches profile for the next turn | in-process |
| M2 | `/model provider/model` ad-hoc switch | in-process |
| M3 | `/provider` inspect and switch | in-process |
| M4 | `/tier` changes approvals from the next turn | in-process |
| X1 | `Ctrl+C` while streaming cancels the turn, REPL survives | in-process + process |
| X2 | `Ctrl+C` while `run_command` runs terminates the job | in-process + process (POSIX) |
| X3 | `Ctrl+C` at idle exits 0 | in-process + process |
| X4 | `/exit`, `/quit` and end of input exit 0 | in-process |
| X5 | Second `Ctrl+C` while cancelling forces exit 130; journal stays valid | process (POSIX) |
| S1 | `/sessions`, `/new`, `/resume <id>` | in-process |
| S2 | `/status` | in-process |
| S3 | `/compact` status and `/compact now` | in-process |
| S4 | `/rules list` and `/rules revoke <id>` | in-process |
| S5 | `/help` and unknown commands | in-process |
| P1 | Conversation context survives restart with `--resume` | process |
| K1 | An API key never appears in output or journals | in-process (mock server) |
| I1 | Adapter isolation includes the CLI registry | isolation test |
| D1 | `dart compile exe` smoke | process |
| E1 | `example/` CLIs and tests unchanged | existing suite |

### 1.2 The first failing test, conversation (R1)

`test/cli/repl_conversation_test.dart`, in-process, `--model scripted:test`:

```text
input:  line("hello")
        waitFor("you> ")
        line("stream 3")
        waitFor("you> ")
        line("recall hello")
        waitFor("you> ")
        line("/exit")
```

Assertions:

1. Output begins with the banner (section 4.1) naming the workspace, `new
   session`, `scripted/scripted`, and tier `safe`.
2. After `hello`, the transcript shows the assistant text `You said: hello`
   followed by a usage line matching
   `^  usage: \d+ in / \d+ out tokens \(turn\), \d+ total \(session\)$`.
3. `stream 3` produces `chunk 1 `, `chunk 2 `, `chunk 3` in three separate
   `write` calls that occur before the usage line of that turn.
4. `recall hello` answers `Earlier you said: hello`, which the scripted model
   can only produce from the conversation history the runtime replays. This
   proves multi-turn context.
5. Exit code 0. The store contains exactly one session whose `workspace` is
   the temp workspace, with three `runFinished{status: completed}` events, and
   the workspace directory is unchanged.

### 1.3 The first failing test, setup (C1)

`test/cli/init_test.dart`, in-process, `FakeHost(os: linux, env:
{HOME: h, ANTHROPIC_API_KEY: "test-key"})`, no config file:

```text
args:   ["init"]
input:  waitFor("Provider"), line("3")
        waitFor("Model"), line("")
        waitFor("API key environment variable"), line("")
        waitFor("Base URL"), line("")
        waitFor("Stream responses"), line("")
        waitFor("Default permission tier"), line("")
        waitFor("Profile name"), line("claude")
        waitFor("Make \"claude\" the default profile"), line("")
```

Assertions: exit 0; `h/.config/flutter-agent-harness/config.json` equals

```json
{
  "schemaVersion": 1,
  "defaultProfile": "claude",
  "profiles": {
    "claude": {
      "provider": "anthropic",
      "model": "claude-sonnet-5-5",
      "apiKeyEnv": "ANTHROPIC_API_KEY",
      "stream": true,
      "tier": "safe"
    }
  }
}
```

and the output ends with `Ready. Run harness in a project directory.` The
string `test-key` appears nowhere in the output or the file.

### 1.4 Setup and configuration (C2 to C9)

- **C2.** `harness init --provider openai --model gpt-4.1-mini --name oa
  --default --non-interactive` writes the profile with `apiKeyEnv:
  OPENAI_API_KEY`, `stream: false` (the registry's default for `openai`, see
  section 7.1), `tier: safe` and makes it the default. No prompt is printed.
  A second identical command exits 1 with `Profile "oa" exists; pass --force
  to replace it.` With `--force` it exits 0 and the file is rewritten
  atomically. Without `--default`, an existing `defaultProfile` is kept; when
  the config has no default yet, the new profile becomes the default.
- **C3.** At the API key variable prompt, entering `sk-proj-abc123...` (any
  value that does not match `^[A-Za-z_][A-Za-z0-9_]*$`, or that matches the
  secret heuristic in section 6.4) prints `That looks like a key, not a
  variable name. Enter the NAME of the environment variable that holds your
  key, for example ANTHROPIC_API_KEY.` and asks again. The flag form
  `--api-key-env sk-...` exits 1 with the same message. The value is not
  echoed back and is never written to disk.
- **C4.** Interactive `init` with an existing profile name asks `Replace
  profile "claude"? [y/N]`. Anything but `y` keeps the file unchanged and
  exits 1 with `Nothing changed.`
- **C5.** Pure unit tests of `resolvePaths` (section 6.2) for every row of the
  resolution table, including `XDG_CONFIG_HOME`, `XDG_DATA_HOME`, `APPDATA`,
  `LOCALAPPDATA`, missing `LOCALAPPDATA`, `HARNESS_CONFIG`, `HARNESS_STORE`,
  `--config`, `--store` and the config file's `store` field.
- **C6.** No config file, `env: {ANTHROPIC_API_KEY: x}`: `harness` starts with
  the banner `anthropic/claude-sonnet-5-5 (from ANTHROPIC_API_KEY, no config
  file)`. With several keys set, the first in registry order (`openai`,
  `anthropic`, `gemini`) wins and the banner says so. `<PREFIX>_MODEL` and
  `<PREFIX>_BASE_URL` are honored exactly as in `example/providers.dart`.
- **C7.** No config, no key, no `--model`: exit 1 with

  ```text
  error: no model configured.
    Run `harness init` to create a profile, or set OPENAI_API_KEY,
    ANTHROPIC_API_KEY or GEMINI_API_KEY, or start offline with
    `harness --model scripted`.
  ```

- **C8.** A profile containing `apiKey`, `api_key`, `key`, `token` or
  `secret` is rejected at load with `config.json: profiles.claude.apiKey:
  plaintext keys are not supported; set apiKeyEnv to the name of an
  environment variable instead.` and exit 1. The offending value is not
  printed.
- **C9.** `/config` and `harness config show` print the effective config as
  indented JSON (section 6.5): API keys appear only as
  `{"apiKeyEnv": "ANTHROPIC_API_KEY", "apiKeySet": true}`, and a base URL's
  user info and query string are replaced with `[redacted]`.

### 1.5 Launch (L1 to L6)

- **L1.** `harness` in workspace `W` with an empty store: the banner prints and
  the prompt `you> ` appears. No session directory exists until the first
  message (or a writing command) is accepted. `/exit` at that point leaves the
  store empty.
- **L2.** With `HARNESS_STORE` unset and `HOME` set to `W` (so the default
  store `W/.local/share/...` is inside the workspace), launch exits 1 with
  `error: the session store W/.local/share/flutter-agent-harness/store is
  inside the workspace W. Run harness from a project directory, or pass
  --store DIR.` The check runs at launch, before any prompt.
- **L3.** Two sessions exist for `W` and one for another workspace.
  `harness --resume` opens the most recently modified session for `W`; the
  banner says `resumed session <id> (N turns)`. With no workspace session,
  `--resume` prints `No previous session for this workspace; starting a new
  one.` and continues as L1.
- **L4.** `harness --session <id>` opens that session. An ID belonging to
  another workspace exits 1 with `Session <id> belongs to workspace <path>.
  Run harness there, or pass --workspace <path>.` An unknown or malformed ID
  exits 1 with `Unknown session <id>.`
- **L5.** When the latest workspace session has a paused turn and neither
  `--resume` nor `--session` is given, the banner adds `Session <id> has a
  paused turn (tokenBudget). Type /resume <id> to continue it.` When it is
  opened, the pause prompt (section 3.6) appears immediately. An interrupted
  turn (crash) prints `Turn <t> was interrupted; its recovery is recorded on
  the next message.`, matching the Phase 3 recovery records.
- **L6.** When `DurableSession.guard` would throw `UnknownEffect` for the
  workspace, the banner prints the unresolved write or command exactly as
  `example/harness.dart show` does, then `Resolve it with /resolve <callId>
  (add --terminate to stop a live command).` Messages are refused with the
  same text until it is resolved. `/resolve` wraps `DurableSession.reconcile`.

### 1.6 Conversation rendering (R2, R3)

- **R2.** A profile with `stream: false` against the mock server: no delta
  writes; the final answer is printed once after the model responds, with the
  same `assistant` styling.
- **R3.** The mock server streams `Hel`, then fails with a retryable error,
  then succeeds with `Hello`. Output shows `Hel`, then on a new line
  `  (partial response discarded; retrying)`, then `Hello`. The final answer
  in the journal is `Hello` only.

### 1.7 Approvals (A1 to A8)

The scripted command `edit note.txt draft ready` reads `note.txt` and
proposes `edit_file` replacing `draft` with `ready` (section 8).

- **A1.** Tier `safe`. The approval block (section 4.4) shows the role, the
  tool `edit_file@1 (write)`, the target `note.txt`, the diff, and the
  options. Input `y`: the file reads `ready`, the journal records
  `approvalDecided{approved: true, grant: once}`, the turn completes.
- **A2.** Input `n`: the file is unchanged, `toolFinished.result.status` is
  `denied`, and the assistant line reports the denial. The REPL is idle again.
- **A3.** Input `s`, then a second message `edit note.txt ready done`: no
  approval block; the tool line shows `(allowed by session grant <grantId>)`.
- **A4.** Input `a`: the output says `Saved workspace rule <ruleId> in
  <store>/policy. Revoke with /rules revoke <ruleId>.`. `/new` then the same
  kind of edit on the same path: no prompt. A process restart, then the same
  edit: no prompt. `/rules list` shows the rule; `/rules revoke <ruleId>`
  prints `Revoked rule <ruleId>.`; the next such edit prompts again.
- **A5.** A proposal whose resource is not bounded (`offers == ["once"]`),
  for example `run sh -c true` (a shell launcher, see `bounded` in
  `lib/policy.dart`), shows only `[y]` and `[n]`. Input `a` prints `Option not offered; denied.`
  and records a denial.
- **A6.** While the scripted model is held mid-stream, the test enters
  `y`. The model then proposes an edit. The approval prompt prints
  `(discarded 1 line typed while the agent was working)` and waits for fresh
  input. The file is unchanged until the next `y`.
- **A7.** `eof()` at the approval prompt: denied, then the REPL exits 0 at the
  next idle prompt because input has ended.
- **A8.** For a diff longer than the preview limit, the block ends with `...
  N more lines ([d] shows the full diff)`. Input `d` prints the full diff and
  repeats the options.

### 1.8 Questions (Q1 to Q4)

The scripted command `ask Which color? | red, blue` calls `ask_user` with two
options; `ask Your name?` asks for free text.

- **Q1.** The question block (section 4.5) lists `1. red` and `2. blue`.
  Input `2`: the assistant answers `You chose blue`. The journal shows
  `questionAnswered` from client `cli-prompt`.
- **Q2.** Input `Ada` to the free-text question: `Hello, Ada`.
- **Q3.** Input `/decline`: the tool result is declined and the assistant
  says `No answer given`.
- **Q4.** `interrupt()` at the question: `questionClosed{reason: cancelled}`,
  `runFinished{status: cancelled}`, output `Turn cancelled.`, idle prompt.

### 1.9 Budgets and pauses (B1 to B4)

A profile with `limits.turnTokens: 300` and the scripted command `bulk
note.txt 50` (50 reads, more than 300 estimated tokens).

- **B1.** The run pauses with `tokenBudget`. The pause block (section 4.6)
  shows the reason, the turn's tokens spent and remaining, and `[t] add
  tokens (+300)  [x] stop this turn`. Input `t 5000`: the REPL calls
  `submit(resume: true, addTokens: 5000)`, the turn completes with `Read 50
  times`, and no completed read or write is executed twice (checked against
  the journal's `toolFinished` count).
- **B2.** Input `x`: `DurableSession.cancelPaused` records the cancellation;
  output `Turn cancelled.`; idle prompt; the next message starts a new turn.
- **B3.** The mock server fails with `unavailable` until a flag flips. Pause
  reason `providerUnavailable`; options `[r] retry  [x] stop this turn`. Flip
  the flag, input `r`: the turn completes.
- **B4.** Like B1, but the input ends at the pause prompt (`eof()`): the REPL
  prints `Turn left paused. Resume it later with harness --resume.` and exits
  0. A new process with `--resume` shows the pause block immediately; `t`
  completes the turn.

### 1.10 Switching (M1 to M4)

- **M1.** Config with profiles `claude` (default) and `fast`. `/model` lists
  both with `*` marking the active one, the provider, model, and whether its
  key variable is set. `/model fast` prints `Active model: fast
  (openai/gpt-4.1-mini). Applies from the next message.` The next turn's
  `configSnapshot.model` records the new provider and model. The config file
  is unchanged.
- **M2.** `/model anthropic/claude-opus-5-5` switches to an ad-hoc model
  using that provider's registry defaults (key variable, base URL, streaming)
  and the current tier. `/model gpt-4.1` (no slash, not a profile name) keeps
  the active provider and changes only the model ID. An unknown provider or
  a missing key variable prints an error and leaves the active model unchanged.
- **M3.** `/provider` prints the registry (section 7.1) with key status.
  `/provider gemini` switches to the first profile whose provider is
  `gemini`, or else to the registry default for `gemini`.
- **M4.** `/tier` prints `Tier: safe (write: ask, exec: ask)`. `/tier yolo`
  prints `Tier: yolo (write: allow, exec: allow). Applies from the next
  message.` and the next `run echo hi` runs without an approval block. `/tier
  root` prints `Unknown tier root. Choose safe, semi_auto or yolo.`

### 1.11 Cancellation and exit (X1 to X5)

- **X1.** `stream 1000 slow` holds the scripted client between chunks.
  `waitFor("chunk 3")`, `interrupt()`: output shows `Cancelling ...` then
  `Turn cancelled.`; the journal ends the turn with
  `runFinished{status: cancelled}` preceded by `cancelRequested`; the idle
  prompt returns; the next message `hello` completes normally in the same
  session. The process variant sends `SIGINT` and asserts the process is still
  alive and answers the next line.
- **X2.** Tier `yolo`, `run sleep 30` (POSIX) or `run ping -n 30 127.0.0.1`
  (Windows, manual). After `waitFor("$ sleep 30")`, `interrupt()`: the journal
  records `jobFinished{status: cancelled}` with `cleanup.remaining` empty, and
  on POSIX the recorded `pid` no longer exists. Back at the prompt within 5
  seconds.
- **X3.** `interrupt()` at the idle prompt: output `Bye.`, exit 0, writer lock
  released.
- **X4.** `/exit`, `/quit` and `eof()` at the idle prompt each exit 0.
- **X5.** A second `interrupt()` while `Cancelling ...` is shown and the turn
  has not settled prints `Forced exit.` and exits 130 without waiting. A new
  process opens the session (`--resume`): the journal passes the
  `SessionWriter` integrity check and the turn is reported as cancelled or
  interrupted, never as completed.

### 1.12 Sessions and inspection (S1 to S5)

- **S1.** `/sessions` lists workspace sessions newest first: short ID (first
  8 hex), full ID, last activity (local time), turns, status
  (`idle`, `paused: <reason>`, `interrupted`), and the first 60 characters of
  the first message. The active session is marked `*`. Sessions of other
  workspaces are never listed. `/new` detaches; the next message creates a
  fresh session. `/resume <id-or-unique-prefix>` switches; an ambiguous prefix
  lists the candidates.
- **S2.** `/status` prints workspace, store, session ID (or `none yet`),
  active profile, provider, model, endpoint origin and kind
  (`native`/`gateway`), streaming, tier, rule store path and active rule
  count, session grants count, cumulative tokens (session, from journal) and
  estimated cost when a price table is configured (`cost: n/a (no prices in
  profile)` otherwise), the latest compaction ID, and the OS isolation status
  (the `isolationWarning` text when unavailable).
- **S3.** `/compact` prints `DurableSession.inspectContext` for the active
  model's context window: estimated tokens, usable window, `send` or
  `reduce`, and the latest compaction ID. `/compact now` forces compaction
  using the active model client as summarizer and prints the new compaction ID
  or the recorded failure reason. Both refuse while a turn is active (rule R2;
  in practice they are only reachable at the idle prompt).
- **S4.** `/rules` and `/rules list` print active workspace rules (ID, effect,
  tool, scope, source, created) and session grants (ID, tool, scope).
  `/rules revoke <id>` revokes a rule (via `RuleStore.revoke`) or a session
  grant (via `DurableSession.revokeGrant`), choosing by which list holds the
  ID. An unknown ID prints `Unknown rule or grant <id>.`
- **S5.** `/help` prints the command table (section 5.1) in at most 20 lines.
  `/hlep` prints `Unknown command /hlep. Did you mean /help? Type /help for
  all commands.` A line starting with `//` is sent to the model as a message
  with one leading slash removed.

### 1.13 Restart, secrets, isolation, build (P1, K1, I1, D1, E1)

- **P1.** Process 1: `remember 42`, `/exit`. Process 2 with `--resume`:
  `recall remember` answers `Earlier you said: remember 42`.
- **K1.** `ANTHROPIC_API_KEY=sentinel-7f3a9c`; the mock server replies 401
  with a body that echoes the request's `x-api-key` header. The error line
  shows `[redacted]`, and the string `sentinel-7f3a9c` appears neither in the
  fake terminal output nor in any file under the store or the config
  directory.
- **I1.** `test/adapter_isolation_test.dart` strips marker lines from both
  `example/providers.dart` and `lib/cli/providers.dart`, and additionally
  asserts that `dart run bin/harness.dart providers` lists the remaining
  providers.
- **D1.** `dart compile exe bin/harness.dart -o <tmp>/harness` succeeds; the
  binary prints the version for `--version`, and with `--model scripted`,
  temp `HARNESS_CONFIG` and `HARNESS_STORE`, and stdin `hello\n/exit\n`,
  prints `You said: hello` and exits 0.
- **E1.** `git diff --stat origin/main -- example/` is empty and the full
  offline suite passes.

## 2. Command line

### 2.1 Synopsis

```text
harness [options]                 Start the interactive REPL in the workspace.
harness init [init options]       Create or update a model profile.
harness config path               Print the config file and store paths.
harness config show               Print the effective, redacted config.
harness providers                 List supported providers as JSON lines.
harness --help | -h               Print usage.
harness --version                 Print "harness <version>".
```

REPL options:

| Option | Meaning |
| --- | --- |
| `--workspace DIR` | Workspace root. Default: current directory. |
| `--config FILE` | Config file. Overrides `HARNESS_CONFIG`. |
| `--store DIR` | Session store. Overrides `HARNESS_STORE` and config `store`. |
| `--profile NAME` | Start with this profile. |
| `--model SPEC` | Start with this model (grammar in section 7.3). |
| `--tier TIER` | Start with this tier: `safe`, `semi_auto` or `yolo`. |
| `--resume` | Open the latest workspace session. |
| `--session ID` | Open this session. Exclusive with `--resume`. |
| `--color` / `--no-color` | Force ANSI styling on or off. |

`--profile` and `--model` are exclusive. Unknown options, missing values and
conflicting options exit 1 with `error: <reason>` and one line pointing to
`harness --help`. `--name=value` and `--name value` are both accepted.

### 2.2 Exit codes

| Code | Meaning |
| --- | --- |
| 0 | Normal exit (`/exit`, idle `Ctrl+C`, end of input), or a subcommand succeeded. |
| 1 | Usage, config, workspace or store error, or `init` changed nothing. |
| 130 | Forced exit by a second `Ctrl+C` during cancellation. |

Turn outcomes (denied, conflict, cancelled, paused) are shown in the REPL and
do not change the process exit code. Scripts that need per-turn exit codes
keep using `example/harness.dart send`.

### 2.3 `harness providers`

Prints one JSON object per registered provider, with the same fields as
`example/harness.dart providers` (`describeProvider`), so the isolation test
can compare them. Never prints key values.

## 3. REPL behavior

### 3.1 Startup sequence

1. Parse arguments (section 2.1).
2. Resolve paths (section 6.2), load and validate config (section 6.3).
3. Resolve the workspace with `resolveSymbolicLinksSync`; it must be an
   existing directory.
4. Check that the store is outside the workspace (L2) using the same rule as
   `SessionStore.create`, before anything is written.
5. Resolve the starting model (section 7.3) and tier (`--tier`, else the
   profile's `tier`, else `safe`). Building the client checks that the key
   variable is set; a missing key is an error at startup only when it came from
   an explicit `--profile` or `--model`; for the default profile it is a
   banner warning and the first message fails with the same text.
6. Select the session: `--session`, `--resume`, or none (lazy, section 3.2).
7. Install the interrupt listener (section 3.7).
8. Print the banner (section 4.1) and any launch notices (L5, L6), then enter
   the idle prompt. If the opened session has a paused turn, enter the pause
   prompt (section 3.6) first.

### 3.2 Sessions

- The REPL owns one `SessionStore(store)`. A workspace session is a store
  entry whose folded `Transcript.workspace` equals the resolved workspace.
- **Lazy creation.** With no session selected, the first accepted message
  (or `/compact now`) calls `SessionStore.create(workspace)` and binds the new
  directory. Inspection commands on an unbound REPL report `No session yet.`
- **Binding.** The REPL holds a `DurableSession(dir, store: store)`. Each
  message calls `submit` with a fresh request ID (`newId()`). The REPL never
  keeps the writer open between turns, so `example/harness.dart show` and
  `events --follow` work on the same session from another terminal while the
  REPL is idle or running.
- **Busy session.** `SessionBusy` from `submit` prints `Session <id> is being
  used by another process. Use /new or /sessions.` and returns to idle.
- **Queued inputs.** After a completed turn, if `InputInbox(dir).queued` holds
  a follow-up sent by another client, the REPL submits it next with its
  recorded request ID and prints `you (queued)> <text>`, exactly like the
  `example/harness.dart` send loop.

### 3.3 Turn execution

For a message `m`, the REPL calls:

```dart
session.submit(
  requestId, m, null, (_) async => false,
  client: activeClient,               // never null in the REPL
  onDelta: renderer.delta,            // textDelta, ephemeral
  onEvent: renderer.event,            // every durable event
  promptQuestion: prompts.question,   // section 3.5
  policy: PolicyOptions(
    tier: activeTier, role: 'coding',
    policyHome: null,                 // defaults to <store>/policy
    passEnv: config.policy.passEnv, block: config.policy.block,
    decisionSource: 'prompt',
    decide: prompts.approval,         // section 3.4
    model: describeActive(),          // section 7.4, no secrets
  ),
  cancel: turnCancellation,           // section 3.7
  contextWindow: profile.contextWindow,
  outputReserve: profile.maxOutputTokens,
  tokenBudget: profile.limits?.turnTokens,
  costLimit: micros(profile.limits?.turnCost),
  prices: profile.pricesJson(),
);
```

`logDeltas` keeps its default (`true`) so a second client following the
journal sees `modelOutputDelta` batches. The REPL always passes a
`ModelClient`, never the bare `Model` function, because `ask_user`,
`history_search`, inputs and compaction need a client.

The returned `TurnOutcome` is rendered (section 4.7). Status `paused` enters
the pause prompt. Any other status prints the usage line and returns to idle.
An exception from `submit` is rendered as an error line (section 4.8) and the
REPL returns to idle; it never exits on a turn error.

### 3.4 Approval prompt

`prompts.approval(event)` receives the `approvalRequested` payload (`name`,
`arguments`, `diff`, `offers`, `role`, `tier`, `resource`, `workspace`,
`ruleStore`, and for commands `command`). It:

1. Discards type-ahead and prints the discard notice if any (A6).
2. Prints the approval block (section 4.4).
3. Reads one line and maps it:

   | Input (trimmed, case-insensitive) | Result |
   | --- | --- |
   | `y`, `yes` | `once` |
   | `s`, `session` | `session` if offered, else denial with `Option not offered; denied.` |
   | `a`, `always` | `workspace` if offered, else denial with the same notice |
   | `n`, `no`, empty line | `deny` |
   | `d`, `diff` | print the full diff, ask again (does not count as an answer) |
   | anything else | `Answer y, n` + offered letters, ask again, at most 3 times, then deny |
   | end of input | `deny`, and the REPL exits at the next idle prompt |
   | `Ctrl+C` | cancel the turn (section 3.7); returns `deny` |

4. After a `workspace` answer, the next `approvalDecided` event carries
   `ruleId`; the renderer prints the saved-rule notice (A4). After `session`,
   it prints `Granted for this session (grant <grantId>). Revoke with /rules
   revoke <grantId>.`

The text of the scope comes from the event, never from the REPL's own
reasoning: for commands `executable <resolved>, arguments starting with
<argsPrefix>, cwd <cwd>`; for files `exact path <path>`.

### 3.5 Question prompt

`prompts.question(q)` receives the `questionAsked` payload. It discards
type-ahead, prints the question block (section 4.5) and reads one line:

| Input | Result |
| --- | --- |
| `1` to `N` (with options) | `{choice: options[i-1].id}` |
| an option ID or exact label (case-insensitive) | `{choice: id}` |
| any non-empty text (no options) | `{text: line}` |
| non-empty text that matches no option (with options) | `Enter an option number, or /decline.` and ask again |
| `/decline` | `{decline: true}` |
| empty line | ask again |
| end of input | `null` (the runtime keeps the question pending; the turn ends as the runtime decides, and the REPL exits at the next idle prompt) |
| `Ctrl+C` | cancel the turn; return `null` |

`submit` already records the answer with client `cli-prompt` and handles
expiry and cancellation (Phase 4, section 4.6). A question answered by another
client while the prompt is open wins: when `submit` returns from the question,
the REPL prints `Answered elsewhere: <answer>` if the recorded answer did not
come from this prompt, and the pending `readLine` result is dropped.

### 3.6 Pause prompt

When a turn returns `paused`, the REPL folds the transcript, takes
`transcript.pause` (`reason`, `remaining`, usage) and prints the pause block
(section 4.6). Options by reason:

| Reason | Options |
| --- | --- |
| `tokenBudget` | `[t] add tokens (+<default>)`, `t <n>` for a custom amount, `[x] stop this turn` |
| `costBudget` | `[c] add budget (+<default> <currency>)`, `c <amount>`, `[x]` |
| `deadline`, `stall`, `contextOverflow`, `providerUnavailable` | `[r] retry`, `[x]` |
| `awaitingAnswer` | the question block for the pending question; the answer is recorded with `DurableSession.answer`, then the turn resumes |

The default top-up is the profile's original limit (`limits.turnTokens` or
`limits.turnCost`). `t`, `c` and `r` call `submit(..., resume: true,
addTokens: n | addCost: micros)` with a fresh request ID and the active model,
then render the outcome like any turn (it may pause again). `x` calls
`cancelPaused(requestId)`. End of input leaves the turn paused (B4). A pause
that cannot be resolved (`Still paused`) prints the runtime's reason and shows
the pause prompt again. While the pause prompt is open, `/` commands are
accepted (so the user can `/model` to another provider, then `r`), except
`/new`, `/resume` and `/exit`, which first ask `The turn is paused. Leave it
paused? [y/N]`.

### 3.7 Interrupts

The REPL listens to `Terminal.interrupts` (section 9.1). The real terminal
maps `ProcessSignal.sigint` on every platform (Dart supports `SIGINT` watching
on Windows through the console control handler) and also `SIGTERM` on POSIX.
If watching throws (`SignalException`), the REPL prints one warning line and
continues without interrupt support; `/exit` still works.

| State | First interrupt | Second interrupt |
| --- | --- | --- |
| Idle prompt | Print `Bye.`, exit 0 | n/a |
| Streaming or tool running | `turnCancellation.cancel()`, print `Cancelling ...` | If the turn has not returned: print `Forced exit.`, exit 130 |
| Approval prompt | Cancel the turn; approval returns `deny` | Forced exit |
| Question prompt | Cancel the turn; question returns `null` | Forced exit |
| Pause prompt | Leave the turn paused, back to idle (`Turn left paused.`) | Exit like idle |
| `init` wizard | Print `Setup cancelled; nothing changed.`, exit 1 | n/a |

Cancellation needs nothing new from the core: `submit` records
`cancelRequested`, aborts the streaming attempt, and the `run_command` job
observes `ctx.cancellation` and runs its process-group or `taskkill` cleanup
before `runFinished{cancelled}`. A fresh `Cancellation` is created for every
`submit` call. The forced exit closes nothing explicitly; Phase 3 and 4 crash
recovery already handle a writer that disappears.

`Ctrl+C` in cooked mode also discards the partially typed line in most
terminals; the REPL does not try to restore it.

### 3.8 Input handling

- One `Terminal.readLine()` consumer for the whole process; the idle prompt,
  approval prompt, question prompt, pause prompt and `init` wizard all read
  through it, so stdin is listened to exactly once.
- While a turn is active and no prompt is open, entered lines are buffered as
  type-ahead. When the turn ends, the first buffered line becomes the next
  input, so a user can type the next message early. When an approval or
  question prompt opens, the buffer is cleared with a notice (rule R3).
- Leading and trailing whitespace is trimmed. An empty line at the idle
  prompt does nothing. A line ending in a backslash continues on the next line
  (prompt `...> `); the joined message keeps the newline. This is the only
  multi-line input mechanism.
- Lines starting with `/` are slash commands, except `//` (section 1.12, S5).

### 3.9 State machine

```text
                +----------- slash command (idle) -----------+
                v                                             |
 Booting ---> Idle --message--> Running --outcome done--> Idle
   |           |                  |  ^                        ^
   | error     | Ctrl+C/EOF/      |  | answer / approve       |
   v           | /exit            |  |                        |
 Exit(1)      Exit(0)             v  |                        |
                          AwaitingApproval / AwaitingAnswer   |
                                  |                           |
                     Ctrl+C       |    paused                 |
 Running ------------------> Cancelling ---outcome---> Idle   |
   |                              | Ctrl+C                    |
   |                              v                           |
   |                           Exit(130)                      |
   +--outcome paused--> Paused --t/c/r--> Running             |
                          |----x / Ctrl+C / EOF---------------+
```

States and what each accepts:

| State | Accepts | Notes |
| --- | --- | --- |
| `Booting` | nothing | Startup sequence 3.1. |
| `Idle` | messages, all slash commands, interrupt, EOF | Prompt `you> `. |
| `Running` | type-ahead, interrupt | Renderer active. |
| `AwaitingApproval` | approval answers, interrupt, EOF | Prompt `approve> `. |
| `AwaitingAnswer` | question answers, interrupt, EOF | Prompt `answer> `. |
| `Cancelling` | interrupt (forces exit) | Lines are ignored with no echo. |
| `Paused` | pause options, slash commands (restricted, 3.6), interrupt, EOF | Prompt `paused> `. |
| `Exit(code)` | nothing | Cancels listeners, releases nothing else (no writer is held). |

The state is an enum on `Repl` and is exposed read-only for tests
(`repl.state`), so a test can assert, for example, that an interrupt in
`AwaitingApproval` moves to `Cancelling` and then `Idle`.

## 4. Output format

All prefixes below are exact. Tests assert them with colors off. Colors are
applied only when enabled (section 4.9) and never change the characters.

### 4.1 Banner

```text
harness 0.1.0
  workspace  /home/ada/src/app
  session    new (created on first message)
  model      claude: anthropic/claude-sonnet-5-5 (streaming)
  tier       safe (write: ask, exec: ask)
  store      /home/ada/.local/share/flutter-agent-harness/store
Type a message, or /help. Ctrl+C cancels a running turn; at the prompt it exits.
```

`session` shows `resumed <id> (<n> turns)` or `<id> (<n> turns)` when opened.
If the platform has no OS isolation for commands, one more line follows:
`  note       <isolationWarning>`.

### 4.2 Turn layout

```text
you> fix the failing test in test/foo_test.dart

I'll read the test first.
  > read_file test/foo_test.dart
  < ok: 42 lines
  > edit_file lib/foo.dart
    --- a/lib/foo.dart
    +++ b/lib/foo.dart
    @@ -3 +3 @@
    -  return a - b;
    +  return a + b;
  ! approval required ...            (section 4.4)
  < ok: lib/foo.dart updated (version 3f2a91c0)
  > run_command dart test test/foo_test.dart
    $ dart test test/foo_test.dart (job 7c1e, pid 41822)
    ... 12s, 3.4 KB output: 00:11 +4: All tests passed!
  < exited 0 in 12.8s
The test passes now.
  usage: 5120 in / 418 out tokens (turn), 9234 total (session), cost ~$0.02 (estimate)
```

| Line kind | Prefix | Source event |
| --- | --- | --- |
| User echo | `you> ` (the prompt itself) | input |
| Assistant text | none, flush left | `onDelta` text, or `runFinished.answer` when not streamed |
| Tool start | `  > <tool> <target>` | `toolProposed` |
| Tool result | `  < <summary>` | `toolFinished` |
| Diff | four spaces, then the diff line | `effectPreviewed` or `approvalRequested.diff` |
| Command spawn | `    $ <executable> <args> (job <id4>, pid <pid>)` | `jobSpawned` |
| Command progress | `    ... <elapsed>, <bytes> output: <lastLine>` | `jobProgress`, at most one line per 5 s |
| Notice | `  (<text>)` | retries, discards, grants, compaction |
| Approval / question / pause | `  ! ` header, options indented | section 4.4 to 4.6 |
| Usage | `  usage: ...` | after every turn outcome |
| Error | `error: <text>` | exceptions, failed turns |

Rules:

- **Separation.** A blank line precedes the assistant's first text of a turn.
  Before any `  >`, `  <`, `  !` or `  usage:` line, the renderer ends a
  partially written assistant line with a newline, so tool lines never splice
  into streamed text.
- **Targets.** `read_file`, `write_file`, `edit_file`: the `path`.
  `list_dir`: the path or `.`. `search_text`: the query in double quotes and
  the path. `run_command`: executable and arguments, shell-quoted for display.
  `job_status` / `job_cancel`: `job <id4>`. `ask_user`: nothing (the question
  block follows). `history_search`: the query. Unknown tools: compact JSON of
  the arguments, truncated to 120 characters.
- **Result summaries.** `ok: <n> lines` for reads, `ok: <n> entries`,
  `ok: <n> matches`, `ok: <path> updated (version <8 hex>)` / `created`,
  `exited <code> in <s>s`, `denied`, `conflict: file changed since it was
  read`, `rejected: <reason>`, `cancelled`, `timed out`. Unknown: `status`.
- **Diff preview.** At most `ui.diffPreviewLines` lines (default 40); then `...
  N more lines` (plus the `[d]` hint inside an approval block). A diff is
  printed once per call even when both `effectPreviewed` and the approval
  block carry it.
- **Progress.** `jobProgress` arrives every second after 2 s; the renderer
  prints the first one and then at most one every 5 s. `lastLine` is cut to
  the terminal width minus the prefix. No carriage-return overwriting, so the
  scrollback stays copyable.
- **Retries.** If deltas were printed for an attempt that then fails or aborts
  (`modelAttemptFailed`, `modelAttemptAborted` without cancellation), print a
  newline and `  (partial response discarded; retrying)` (R3). Text from a
  discarded attempt is never presented as the final answer.
- **Compaction.** `compactionStarted` prints `  (compacting context ...)`;
  `compactionCommitted` prints `  (context compacted: <compactionId>)`;
  `compactionFailed` prints the failure reason.
- **Inputs.** `inputApplied` from another client prints `  (input from
  <source>: <first 60 chars>)`.

### 4.3 Usage line

Computed from the journal after each outcome (rule R1): `in` and `out` are
the sums of `usage.inputTokens` and `usage.outputTokens` over
`modelResponded`, `modelAttemptFailed` and `modelAttemptAborted` rows of this
turn; `total` is the same over the session. Cost appears only when the profile
has `prices`; it is `(inputTokens * inputPerMillion + outputTokens *
outputPerMillion) / 1e6`, labeled `(estimate)`, with the currency symbol for
`USD` and the code otherwise. When a provider reported no usage, the line says
`usage: not reported by provider`.

### 4.4 Approval block

```text
  ! approval required
    role      coding
    tool      edit_file@1 (write)
    target    file lib/foo.dart
    tier      safe
    diff      (shown above)
    [y] once     allow this call only
    [s] session  allow exact path lib/foo.dart for the rest of this session
    [a] always   allow exact path lib/foo.dart in workspace /home/ada/src/app until revoked
                 (saved in /home/ada/.local/share/flutter-agent-harness/store/policy)
    [n] deny
approve> 
```

For commands, `target` is `command <executable> <args> in cwd <cwd>` and the
scope text is `executable <resolved>, arguments starting with <argsPrefix>,
cwd <cwd>`. Lines for options not in `offers` are omitted. When the diff was
not already printed for this call, it is printed inside the block instead of
`(shown above)`.

### 4.5 Question block

```text
  ? Which color?
    1. red
    2. blue
    Type a number, or /decline.
answer> 
```

Without options: `Type your answer, or /decline.`

### 4.6 Pause block

```text
  ! turn paused: token budget reached
    used       312 tokens this turn (limit 300, remaining 0, estimate)
    [t] add 300 tokens   (or: t <number>)
    [x] stop this turn
paused> 
```

Reason texts: `token budget reached`, `cost budget reached`, `deadline
passed`, `the agent is repeating itself (stall)`, `context window is full and
could not be reduced`, `provider unavailable`, `waiting for your answer`.

### 4.7 Outcome lines

| Status | Line |
| --- | --- |
| `completed` | usage line only |
| `cancelled` | `Turn cancelled.` then usage |
| `failed` | `error: turn failed: <reason>` then usage |
| `incomplete` | `Turn stopped: <reason>` then usage |
| `paused` | pause block |
| duplicate | never happens (fresh request IDs) |

### 4.8 Errors

`error: <message>` on the error stream for startup failures and on the output
stream inside the REPL (so it stays in order with the transcript). Exception
text passes through the secret redactor (section 6.4) first. Stack traces are
printed only when `HARNESS_DEBUG=1`.

### 4.9 Color

Enabled when `--color`, or when none of `--no-color`, `NO_COLOR` (non-empty)
and `TERM=dumb` apply and `stdout.hasTerminal` and
`stdout.supportsAnsiEscapes` are both true. Palette: user prompt bold;
assistant text default; tool lines dim cyan; diff `+` green, `-` red, `@@`
cyan; approval/pause headers yellow bold; errors red; usage dim. Only SGR
codes (`ESC[...m`) are used; nothing moves the cursor.

## 5. Slash commands

### 5.1 Command table

```text
/help                         Show this list.
/model [NAME|PROVIDER/MODEL|MODEL]
                              List models, or switch for the next message.
/provider [NAME]              List providers, or switch provider.
/tier [safe|semi_auto|yolo]   Show or set the permission tier.
/rules [list | revoke ID]     Show or revoke workspace rules and session grants.
/sessions                     List sessions for this workspace.
/new                          Start a new session on the next message.
/resume ID                    Switch to another session of this workspace.
/status                       Show workspace, session, model, tier and usage.
/config                       Show the effective config, secrets redacted.
/compact [now]                Show context size, or compact now.
/resolve CALL [--terminate]   Record the outcome of an interrupted effect.
/exit, /quit                  Leave harness.
```

### 5.2 Grammar

```text
line      := "/" name (SP arg)*        ; at the idle or pause prompt
name      := [a-z]+
arg       := bare | quoted
bare      := 1*(any char except SP and DQUOTE)
quoted    := DQUOTE *(any char except DQUOTE, or \" ) DQUOTE
```

Names are case-insensitive. Too many or too few arguments print the command's
usage line (`Usage: /tier [safe|semi_auto|yolo]`). An unknown name suggests
the closest command by edit distance 2 or less. Commands are parsed by a pure
function `parseSlash(String) -> SlashCommand | SlashError`, unit-tested
separately from execution.

### 5.3 Semantics

| Command | Effect | Writes? |
| --- | --- | --- |
| `/model` | Section 7.3 grammar. Takes effect at the next `submit` (including a pause resume). | No |
| `/provider` | Section 1.10 M3. | No |
| `/tier` | Sets the REPL tier for the next `submit`. Recorded by the runtime in that turn's `configSnapshot`. | No |
| `/rules revoke` | `RuleStore.revoke` or `revokeGrant`. | Yes (idle only) |
| `/sessions`, `/status`, `/config`, `/compact` | Read only. | No |
| `/compact now` | `inspectContext(compact: true, summarizer: activeClient)`. | Yes (idle only) |
| `/new` | Unbinds the session (lazy creation). | No |
| `/resume` | Binds another workspace session; shows its pause prompt if paused. | No |
| `/resolve` | `DurableSession.reconcile(call, requestId, terminate:)`. | Yes (idle only) |
| `/exit`, `/quit` | Exit 0. | No |

Model, provider and tier changes are REPL state only; they never edit the
config file. `harness init` is the only command that writes the config.

## 6. Configuration

### 6.1 Files and directories

| Item | Default location |
| --- | --- |
| Config file | `<configHome>/flutter-agent-harness/config.json` |
| Session store | `<dataHome>/flutter-agent-harness/store` |
| Workspace rules | `<store>/policy` (runtime default for `policyHome`) |

The harness never creates files in the workspace on its own. The config
directory is created by `harness init` only; the store directory is created
on the first session.

### 6.2 Path resolution

`resolvePaths(HostPlatform host, {String? configFlag, String? storeFlag})` is a
pure function over the injected OS name and environment.

Config file, first match wins:

1. `--config FILE`
2. `HARNESS_CONFIG`
3. Linux and macOS: `$XDG_CONFIG_HOME/flutter-agent-harness/config.json` if
   `XDG_CONFIG_HOME` is set and absolute, else
   `$HOME/.config/flutter-agent-harness/config.json`
4. Windows: `%APPDATA%\flutter-agent-harness\config.json`; if `APPDATA` is
   unset, `%USERPROFILE%\AppData\Roaming\flutter-agent-harness\config.json`

Store directory, first match wins:

1. `--store DIR`
2. `HARNESS_STORE`
3. Config `store` (absolute, or `~/`-prefixed and expanded)
4. Linux and macOS: `$XDG_DATA_HOME/flutter-agent-harness/store` if set and
   absolute, else `$HOME/.local/share/flutter-agent-harness/store`
5. Windows: `%LOCALAPPDATA%\flutter-agent-harness\store`, else
   `%USERPROFILE%\AppData\Local\flutter-agent-harness\store`

macOS uses the XDG-style locations, not `~/Library`, because developers
expect CLI config under `~/.config` and the paths stay identical to Linux.
Relative values from flags and environment variables resolve against the
process's current directory. If neither `HOME` (POSIX) nor `USERPROFILE`
(Windows) is available and no override is given, startup fails with `error:
cannot determine the home directory; pass --config and --store.`

`harness config path` prints both resolved paths and which rule chose each.

### 6.3 Schema

```json
{
  "schemaVersion": 1,
  "defaultProfile": "claude",
  "store": "~/agent-sessions",
  "policy": {
    "passEnv": ["FLUTTER_ROOT"],
    "block": ["rm"]
  },
  "ui": {
    "diffPreviewLines": 40,
    "color": "auto"
  },
  "profiles": {
    "claude": {
      "provider": "anthropic",
      "model": "claude-sonnet-5-5",
      "apiKeyEnv": "ANTHROPIC_API_KEY",
      "baseUrl": "https://api.anthropic.com",
      "stream": true,
      "tier": "safe",
      "contextWindow": 200000,
      "maxOutputTokens": 8192,
      "instructionsFile": "~/.config/flutter-agent-harness/instructions.md",
      "limits": { "turnTokens": 400000, "turnCost": 2.5 },
      "prices": { "inputPerMillion": 3, "outputPerMillion": 15, "currency": "USD" }
    }
  }
}
```

| Field | Type | Required | Default / rule |
| --- | --- | --- | --- |
| `schemaVersion` | int | yes | Must be `1`. A higher version exits 1: `Config schema N is newer than this harness supports.` |
| `defaultProfile` | string | no | Must name a profile. |
| `store` | string | no | Section 6.2. |
| `policy.passEnv`, `policy.block` | string arrays | no | Passed to `PolicyOptions`. |
| `ui.diffPreviewLines` | int 5..1000 | no | 40 |
| `ui.color` | `auto`, `always`, `never` | no | `auto` |
| `profiles` | object | yes (may be empty) | Keys match `^[a-z0-9][a-z0-9._-]{0,31}$`. |
| `provider` | string | yes | A registered provider (section 7.1). |
| `model` | string | yes | Non-empty, no whitespace. |
| `apiKeyEnv` | string | no | Registry default (`OPENAI_API_KEY`, `ANTHROPIC_API_KEY`, `GEMINI_API_KEY`). Must match `^[A-Za-z_][A-Za-z0-9_]*$`. |
| `baseUrl` | string | no | Registry default. `http` or `https` absolute URL. |
| `stream` | bool | no | Registry default (`false` for `openai`, `true` otherwise). |
| `tier` | `safe`, `semi_auto`, `yolo` | no | `safe` |
| `contextWindow` | int > 0 | no | 128000 (runtime default) |
| `maxOutputTokens` | int > 0 | no | 8192 |
| `instructionsFile` | string | no | Read at client build into `client.instructions`. |
| `limits.turnTokens` | int > 0 | no | No limit. |
| `limits.turnCost` | number > 0 | no | No limit. Requires `prices`. |
| `prices` | object | no | `inputPerMillion`, `outputPerMillion` >= 0, `currency` string. |

Validation:

- Type errors, missing required fields, bad enum values, a `defaultProfile`
  that names no profile, `limits.turnCost` without `prices`, and any secret
  field (C8) exit 1 with `config.json: <json.path>: <reason>`.
- Unknown fields produce one warning line each at startup (`config.json:
  profiles.claude.temprature: unknown field, ignored`) and are preserved when
  `init` rewrites the file.
- Invalid JSON exits 1 with the file path and the parser's offset.
- A missing config file is not an error (zero-config, section 7.3).

`pricesJson()` produces the runtime's price shape `{inputPerMillion,
outputPerMillion, currency, key: "<provider>/<model>"}`, matching
`pricesFor` in `example/constraints.dart`.

### 6.4 Secret handling

1. **Never stored.** The config holds only `apiKeyEnv`. Field names `apiKey`,
   `api_key`, `key`, `token`, `secret` (any case, any profile) are rejected
   (C8). `init` never asks for a key value.
2. **Read late.** The key is read from the environment only when a client is
   built (startup, `/model`, `/provider`, pause resume) and passed straight to
   the adapter constructor. The REPL keeps no copy beyond the client object.
3. **Never shown.** `/config`, `/status`, `harness config show`,
   `providers` and the `configSnapshot` (through `describeActive`, section
   7.4) carry `apiKeyEnv` and `apiKeySet: true|false` only.
4. **Redactor.** `SecretRedactor` collects the values of every `apiKeyEnv`
   variable referenced by any profile, the three standard key variables, and
   every environment variable whose name ends in `_API_KEY`, `_TOKEN` or
   `_SECRET`, ignoring values shorter than 8 characters. Every string the
   REPL writes to the terminal (errors, tool results, assistant text,
   question text) passes through it, replacing each occurrence with
   `[redacted]` (K1). It is a terminal-side safety net; journals are kept
   secret-free by construction, because adapters never put headers or keys
   into events.
5. **Base URLs.** Shown only as origin plus path; user info and query
   strings are replaced with `[redacted]`.
6. **Secret-shaped input.** The `init` variable-name check also rejects
   values that start with `sk-`, `sk_`, `AIza`, `xai-`, `ghp_`, or are longer
   than 40 characters with mixed letters and digits (C3).
7. **Environment of commands.** Unchanged: `run_command` uses the Phase 3
   environment allowlist, so key variables are not passed to child processes
   unless the user lists them in `policy.passEnv`.

### 6.5 Redacted effective config

`/config` and `harness config show` print:

```json
{
  "configFile": "/home/ada/.config/flutter-agent-harness/config.json",
  "configFileSource": "default",
  "store": "/home/ada/.local/share/flutter-agent-harness/store",
  "storeSource": "default",
  "defaultProfile": "claude",
  "active": {"profile": "claude", "provider": "anthropic", "model": "claude-sonnet-5-5", "tier": "safe"},
  "profiles": {
    "claude": {"provider": "anthropic", "model": "claude-sonnet-5-5",
               "apiKeyEnv": "ANTHROPIC_API_KEY", "apiKeySet": true,
               "endpoint": "https://api.anthropic.com", "endpointKind": "native",
               "stream": true, "tier": "safe"}
  },
  "warnings": []
}
```

### 6.6 `harness init`

Flags:

| Flag | Meaning |
| --- | --- |
| `--provider NAME` | Provider. Required with `--non-interactive`. |
| `--model ID` | Model. Default: registry default (or `<PREFIX>_MODEL`). |
| `--name NAME` | Profile name. Default: the provider name. |
| `--api-key-env NAME` | Key variable name. Default: registry default. |
| `--base-url URL` | Base URL. Default: none (registry default used at run time). |
| `--stream on\|off` | Default: registry default. |
| `--tier TIER` | Default: `safe`. |
| `--default` / `--no-default` | Make it the default profile, or not. |
| `--force` | Replace an existing profile without asking. |
| `--non-interactive` | Never prompt; use defaults. Implied when stdin is not a terminal and `--provider` is given. |
| `--config FILE` | Config file to write. |

Interactive flow (`[...]` is the default taken on an empty line; any flag
given on the command line skips its question):

```text
$ harness init
Config file: /home/ada/.config/flutter-agent-harness/config.json (new)

Provider:
  1. openai            OpenAI Chat Completions   OPENAI_API_KEY is set
  2. openai-responses  OpenAI Responses          OPENAI_API_KEY is set
  3. anthropic         Anthropic Messages        ANTHROPIC_API_KEY is set
  4. gemini            Google Gemini             GEMINI_API_KEY is not set
Choose 1-4 [3]: 
Model [claude-sonnet-5-5]: 
API key environment variable [ANTHROPIC_API_KEY]: 
Base URL, empty for https://api.anthropic.com []: 
Stream responses? [Y/n]: 
Default permission tier: safe asks before writes and commands,
  semi_auto asks before commands, yolo never asks. [safe]: 
Profile name [anthropic]: claude
Make "claude" the default profile? [Y/n]: 

Saved profile "claude" (anthropic/claude-sonnet-5-5) as the default.
Ready. Run harness in a project directory.
```

The default provider choice is the first provider whose key variable is set,
else `1`. If the chosen key variable is not set, the last lines become:

```text
ANTHROPIC_API_KEY is not set in this shell. Set it before running harness:
  macOS/Linux:  export ANTHROPIC_API_KEY=<your key>
  PowerShell:   $env:ANTHROPIC_API_KEY = "<your key>"
  cmd.exe:      set ANTHROPIC_API_KEY=<your key>
Then run harness in a project directory.
```

Writing: read the existing file (if any, validating it; a corrupt file exits
1 untouched), merge the profile, keep unknown fields, write to
`config.json.<random>.tmp` in the same directory with `flush: true`, then
rename over `config.json`. On POSIX the directory is created with the
process's default mode; no secret is stored, so no special permissions are
required. `init` makes no network request.

## 7. Models and providers

### 7.1 CLI provider registry

`lib/cli/providers.dart` holds the CLI's own registry, separate from
`example/providers.dart` (which stays unchanged). Each line that references
an adapter carries the `// adapter:<family>` marker, exactly like the example:

| Provider | Adapter class | Env prefix | Default base URL | Default model | Stream default |
| --- | --- | --- | --- | --- | --- |
| `openai` | `OpenAiChatClient` | `OPENAI` | `https://api.openai.com/v1` | `gpt-4.1-mini` | off |
| `openai-responses` | `OpenAiResponsesClient` | `OPENAI` | `https://api.openai.com/v1` | `gpt-4.1-mini` | on |
| `anthropic` | `AnthropicClient` | `ANTHROPIC` | `https://api.anthropic.com` | `claude-sonnet-5-5` | on |
| `gemini` | `GeminiClient` | `GEMINI` | `https://generativelanguage.googleapis.com/v1beta` | `gemini-2.5-flash` | on |

`scripted` is not in the registry; it is a reserved model spec handled before
registry lookup, so removing every adapter family still leaves a working
offline CLI.

### 7.2 Client construction

`ClientFactory.build(ModelSelection s, Map<String, String> env) ->
ModelClient` mirrors `nativeClient` in `example/providers.dart`:
`entry.constructor(model, key, ioTransport(baseUrl, idle: 120s), stream,
maxOutputTokens)`, then `instructions` from `instructionsFile`, and
`thinkingBudget` from `ANTHROPIC_THINKING_BUDGET` for `anthropic`. The
factory is injected into `Harness`, so tests substitute the scripted client
or a client pointed at the mock server without touching the environment.

### 7.3 Model selection grammar

Used by `--model SPEC` and `/model SPEC`, resolved in this order:

1. `scripted` → the offline `ScriptedClient`.
2. A profile name → that profile.
3. `<provider>/<model>` with a registered provider → ad-hoc selection with
   registry defaults for that provider.
4. Any other token → ad-hoc selection: the active (or default) provider with
   this model ID.

Starting model without `--model` or `--profile`: config `defaultProfile`,
else the only profile if exactly one exists, else zero-config from the first
registry provider whose `<PREFIX>_API_KEY` is set (with `<PREFIX>_MODEL` and
`<PREFIX>_BASE_URL` honored), else error C7.

Switching provider between turns of one session is supported by the runtime:
history in the journal is provider-neutral, and provider continuations are
keyed by adapter and ignored by other adapters (Phase 4, section 2.7).

### 7.4 What is recorded

`describeActive()` builds `PolicyOptions.model` with the same keys as
`describeProvider` (`mode: live` or `scripted`, `provider`, `adapter`,
`model`, `apiKeyVariable`, `configured`, `endpointOrigin`, `endpointKind`,
`stream`, `contextWindow`, `maxOutputTokens`) plus `profile` (the profile name
or `null` for ad-hoc). The runtime copies the string and int fields into
`configSnapshot.model`. No key value is ever placed in this map.

## 8. Offline scripted agent

`ScriptedClient implements ModelClient, StreamingMode` with `adapter ==
'scripted'`, `streaming == true`. It is deterministic, reads only the history
the runtime passes, and emits `TextDelta`, `CallFragment`, `UsageReported`
(input = total characters of history / 4, output = characters emitted / 4)
and `AttemptCompleted`. It decides from the latest real user message (the
last `role: user` entry without an `origin`) and the tool results after it.

| Message pattern | Behavior |
| --- | --- |
| `hello` (or any unmatched text) | Answer `You said: <text>`. |
| `stream <n> [slow]` | Answer `chunk 1 ` ... `chunk n` as n separate deltas. `slow` waits 50 ms between chunks, or on the injected gate in tests. |
| `remember <text>` | Answer `OK`. |
| `recall <text>` | Answer `Earlier you said: <m>` where m is the latest earlier user message containing `<text>`, else `I do not remember <text>`. |
| `read <path>` | Call `read_file`, then answer with its content's first line. |
| `edit <path> <old> <new>` | Call `read_file`, then `edit_file` (`oldText`, `newText`) with the read version; answer `Edited <path>` or the result status (`denied`, `conflict`, ...). |
| `write <path> <text>` | Call `write_file`; answer `Wrote <path>` or the status. |
| `run <command line>` | Call `run_command` (split on whitespace); answer `exit <code>: <last stdout line>` or the status. |
| `ask <question> [\| a, b, ...]` | Call `ask_user` (options from the comma list, IDs `a`, `b`, ...); answer `You chose <label>`, `Hello, <text>`, or `No answer given`. |
| `bulk <path> <n>` | Read the path n times, one call per model request; answer `Read <n> times`. |
| `fail <kind>` | Throw `ModelError(kind)` on the first attempt and answer `Recovered` on the next (for retry rendering). |

Compaction requests (`origin: compaction`) get the same fixed JSON summary as
`example/scripted_stream.dart`. The client is also exported for tests with a
constructor parameter `gate`, a function returning a `Future<void>` awaited
before each chunk.

## 9. Testable I/O boundary

### 9.1 Interfaces (`lib/cli/host.dart`)

```dart
abstract interface class Terminal {
  /// Next input line without its terminator, or null at end of input.
  /// Only one call may be outstanding at a time.
  Future<String?> readLine();
  void write(String text);              // output stream, no newline added
  void writeError(String text);         // error stream, no newline added
  bool get inputIsTerminal;             // controls --non-interactive defaults
  bool get supportsAnsi;
  int get columns;                      // 80 when unknown
  Stream<void> get interrupts;          // one event per Ctrl+C / SIGINT
}

abstract interface class HostPlatform {
  String get os;                        // 'linux' | 'macos' | 'windows' | ...
  Map<String, String> get environment;
  Directory get currentDirectory;
  DateTime now();
  String get version;                   // harness version string
}

class HarnessHost {
  final Terminal terminal;
  final HostPlatform platform;
  final ClientFactory clients;
  HarnessHost(this.terminal, this.platform, this.clients);
  factory HarnessHost.io();             // IoTerminal, IoPlatform, ClientFactory.real()
}
```

Real implementations (`IoTerminal`, `IoPlatform`) are the only code in
`lib/cli/` that touches `stdin`, `stdout`, `stderr`, `ProcessSignal` and
`Platform`. `IoTerminal.readLine` wraps a single
`StreamIterator(stdin.transform(utf8.decoder).transform(LineSplitter()))`
(on Windows, `systemEncoding` is used when `stdin.hasTerminal`, so non-ASCII
console input decodes correctly). `write` uses `stdout.write`, which is
unbuffered enough for deltas; `flush` is awaited only at exit.

### 9.2 Entry points

```dart
// bin/harness.dart
import 'dart:io';
import 'package:flutter_agent_harness/cli/harness_cli.dart';

Future<void> main(List<String> args) async {
  exitCode = await Harness(HarnessHost.io()).run(args);
  await stdout.flush();
  exit(exitCode); // ends signal listeners and stdin promptly
}
```

`Harness.run(args)` returns the exit code and never calls `exit` itself; it
cancels its interrupt subscription and finishes the terminal before
returning, so in-process tests can run many REPLs in one isolate.

### 9.3 Module layout

| File | Responsibility | Touches I/O |
| --- | --- | --- |
| `bin/harness.dart` | Entry point only | via `HarnessHost.io()` |
| `lib/cli/harness_cli.dart` | `Harness`: subcommand dispatch, startup sequence | injected |
| `lib/cli/args.dart` | Argument parser (pure) | no |
| `lib/cli/host.dart` | Interfaces and `Io*` implementations | yes (only file) |
| `lib/cli/paths.dart` | `resolvePaths` (pure) | no |
| `lib/cli/config.dart` | Schema, load, validate, merge, atomic save, redaction | files |
| `lib/cli/init.dart` | `init` wizard and flags | injected |
| `lib/cli/providers.dart` | Registry with adapter markers, `ClientFactory` | env via host |
| `lib/cli/scripted_client.dart` | Offline model | no |
| `lib/cli/repl.dart` | `Repl` state machine, turn loop, type-ahead | injected |
| `lib/cli/slash.dart` | `parseSlash` (pure) and command handlers | injected |
| `lib/cli/prompts.dart` | Approval, question and pause prompts | injected |
| `lib/cli/render.dart` | Event and delta rendering, color, diff truncation, usage | injected |
| `lib/cli/redact.dart` | `SecretRedactor` (pure) | no |
| `lib/cli/version.dart` | `const harnessVersion = '0.1.0'` | no |

`lib/cli/` may import any public core library. No core library imports
`lib/cli/`. A test (`test/cli/boundary_test.dart`) scans `lib/**/*.dart`
outside `lib/cli/` for `cli/` imports and scans `lib/cli/` (except `host.dart`)
for `stdin`, `stdout`, `stderr`, `ProcessSignal`, `Platform.environment` and
`exit(`.

### 9.4 How tests drive the REPL

```dart
final term = FakeTerminal([
  line('edit note.txt draft ready'),
  waitFor('approve> '),
  line('y'),
  waitFor('you> '),
  interrupt(),
]);
final code = await Harness(HarnessHost(term, fakePlatform(store, work),
    ClientFactory.scriptedOnly())).run(['--model', 'scripted']);
expect(code, 0);
expect(term.plain, contains('  ! approval required'));
expect(File('${work.path}/note.txt').readAsStringSync(), 'Status: ready\n');
expect(journal(store).where((e) => e['type'] == 'approvalDecided').single['grant'], 'once');
```

`waitFor` matches against output written since the previous `waitFor`, so the
same prompt text can be awaited repeatedly. A `FakeTerminal` that runs out of
script steps while the REPL waits for input fails the test with the last 20
output lines, rather than hanging. Each test has a 30-second timeout.

## 10. Compatibility and repository changes

- `pubspec.yaml`: add `executables: {harness: harness}`. No dependency or
  SDK constraint change; `pubspec.lock` unchanged.
- `example/`: no change.
- `test/adapter_isolation_test.dart`: marker filtering applies to
  `example/providers.dart` and `lib/cli/providers.dart`; adds the
  `bin/harness.dart providers` assertion (I1).
- `tool/adapters.json`: unchanged unless a new family-specific test file is
  added (the live REPL test, section 11.2, is family-neutral and skips
  families whose key is unset, so it is not listed).
- `README.md`: a new first section, "Interactive CLI", with install, `init`,
  first session, slash commands, and paths. Existing sections stay.
- `.gitignore`: nothing needed; the default store is outside the repository.
- Journals written by `harness` are ordinary Phase 4 journals. The only new
  key is `profile` inside `configSnapshot.model`, which existing readers
  ignore.

## 11. Verification checklist

Run from the repository root with the pinned Dart SDK. Every item must pass
before review.

### 11.1 Offline (required, CI)

1. `dart pub get --enforce-lockfile` (no lockfile change).
2. `dart format --output=none --set-exit-if-changed .`
3. `dart analyze --fatal-infos`
4. `dart test test/cli -r expanded` covers every in-process scenario in
   section 1.1 (C1 to C9, L1 to L6, R1 to R3, A1 to A8, Q1 to Q4, B1 to B3,
   M1 to M4, X1, X3, X4, S1 to S5, K1) plus unit tests for `parseArgs`,
   `parseSlash`, `resolvePaths` (all OS rows), config validation,
   `SecretRedactor`, diff truncation and usage folding.
5. `dart test test/cli/process_test.dart` covers C2, A4 restart, B4, P1, X1
   and X3 with real processes, and on POSIX X2 (no surviving pid) and X5
   (exit 130, journal reopens).
6. `dart test --exclude-tags live,isolation` passes: the full existing suite,
   including `demo_test.dart`, `policy_cli_test.dart` and the Phase 4
   acceptance tests, untouched (E1).
7. `git diff --stat origin/main -- example/` prints nothing.
8. `dart test --tags isolation` (I1).

### 11.2 Live (gated, manual or nightly)

`test/cli/live_repl_test.dart`, tagged `live`, runs once per provider whose
key variable is set (`OPENAI_API_KEY` for `openai` and `openai-responses`,
`ANTHROPIC_API_KEY`, `GEMINI_API_KEY`), in-process with the real
`ClientFactory`, tier `semi_auto`, a temp workspace containing `note.txt`
(`Status: draft`):

1. Message: `Change the status in note.txt from draft to ready, then tell me
   the new first line.` The test approves nothing (semi_auto allows writes).
   Assert the file reads `Status: ready`, at least one delta write happened
   before the usage line (streaming providers), and the usage line reports
   tokens.
2. Message: `What did you change in the previous turn?` Assert the answer
   mentions `ready` (context across turns).
3. Message: `Run "dart --version" and report the result.` Assert an approval
   block appears (exec asks in semi_auto), answer `y`, and the answer
   contains `Dart`.
4. Message: `Count slowly from 1 to 200, one number per line.` After the first
   delta, `interrupt()`. Assert `Turn cancelled.` and that a following
   `hello` completes.

Record each run in the PR description as `provider, model, endpoint kind
(native or gateway), date, pass/fail`, as Phase 4 does.

Manual live smoke, one provider:

```sh
export ANTHROPIC_API_KEY=...            # never committed
export HARNESS_CONFIG=$(mktemp -d)/config.json HARNESS_STORE=$(mktemp -d)
dart run bin/harness.dart init --provider anthropic --default --non-interactive
cd "$(mktemp -d)" && printf 'Status: draft\n' > note.txt
dart run /path/to/repo/bin/harness.dart
# you> change draft to ready in note.txt   -> approve with y
# you> /status, /tier semi_auto, /model, Ctrl+C during a long answer, /exit
```

### 11.3 Build smoke (required, CI)

```sh
out=$(mktemp -d)
dart compile exe bin/harness.dart -o "$out/harness"
"$out/harness" --version                      # prints: harness 0.1.0
work=$(mktemp -d)
printf 'hello\n/exit\n' | HARNESS_CONFIG="$out/c.json" HARNESS_STORE="$out/s" \
  "$out/harness" --workspace "$work" --model scripted | grep -q 'You said: hello'
dart pub global activate --source path . && harness --version
```

### 11.4 Manual platform pass (before release)

On a Windows 11 terminal (Windows Terminal and the legacy console) and on
macOS Terminal, with `--model scripted`: banner and colors render, `Ctrl+C`
during `stream 1000 slow` cancels and the REPL survives, `Ctrl+C` at idle
exits, `run ping -n 30 127.0.0.1` with tier `yolo` is cancelled by `Ctrl+C`
with no `ping` process left (Task Manager), `harness config path` shows
`%APPDATA%` and `%LOCALAPPDATA%` locations, non-ASCII input (`hello é`) round-
trips. Record results in the PR.

## 12. Runtime surface used

No core change is required. The CLI uses only these public APIs:

| Need | API |
| --- | --- |
| Create, list, find sessions | `SessionStore.create`, `.list`, `.resolveId`; `Session.history`; `Transcript.fold` |
| Run and resume turns | `DurableSession.submit` (client, resume, onDelta, onEvent, promptQuestion, policy, cancel, tokenBudget, costLimit, prices, addTokens, addCost, contextWindow, outputReserve) |
| Approvals, rules, grants | `PolicyOptions.decide`; `createPolicy(...).rules` (`RuleStore.list`, `.revoke`) and `.grants`; `DurableSession.revokeGrant` |
| Questions | `promptQuestion`; `DurableSession.answer`; `questions()` |
| Pauses | `Transcript.pause`; `DurableSession.cancelPaused` |
| Cancellation | `Cancellation` |
| Compaction | `DurableSession.inspectContext` |
| Recovery | `DurableSession.guard`, `.observation`, `.reconcile`; `UnknownEffect`; `SessionBusy`; `commandObservation` |
| Queued follow-ups | `InputInbox.queued` |
| Isolation status | `isolationWarning`, `isolation` |
| Providers | the four adapter constructors, `ioTransport` |

If implementation discovers a missing hook, it is added under rule R4 and
listed in the PR description.

## 13. Build order

Each step starts with its failing test.

1. `args.dart`, `paths.dart`, `redact.dart`, `slash.dart` parser: unit tests
   (C5, S5 parsing).
2. `config.dart`: load, validate, save (C8, C9, schema table).
3. `host.dart` interfaces, `FakeTerminal`, `FakeHost`; `Harness.run` with
   `--help`, `--version`, `config path|show`, `providers`.
4. `scripted_client.dart` with its own unit tests.
5. **R1** (section 1.2): `repl.dart` idle loop, lazy session, `render.dart`
   deltas and usage. Then L1 to L5, C6, C7, S1, S2, X3, X4, P1.
6. **C1** (section 1.3) and C2 to C4: `init.dart`.
7. Approvals A1 to A8 (`prompts.dart`, rules S4).
8. Questions Q1 to Q4; pauses B1 to B4.
9. Interrupts X1, X2, X5; type-ahead.
10. Switching M1 to M4; `/compact` S3; `/resolve` L6.
11. Real providers: `providers.dart` registry, `ClientFactory`, R2, R3, K1,
    isolation I1.
12. Process tests, build smoke D1, README, live test, manual platform pass.

## 14. Handoff summary

For the implementation engineer:

- **What to build:** `bin/harness.dart` (thin) and `lib/cli/*` (section 9.3),
  plus `executables` in `pubspec.yaml`, the README section, the isolation test
  update, and the tests listed in section 11. No core or `example/` changes.
- **Start here:** R1 (section 1.2), then C1 (section 1.3). Follow section 13.
- **Key decisions:** natural-scroll output with fixed ASCII line prefixes
  (section 4.2); one stdin reader with type-ahead discarded before any
  approval or question (R3); default session is new and created lazily,
  `--resume` picks the latest workspace session; store and rules live in the
  user data directory, and launch fails clearly if the store would be inside
  the workspace (L2); config holds only key variable names, and a terminal
  redactor is the safety net (section 6.4); `/model`, `/provider` and `/tier`
  change REPL state for the next `submit` only; offline `scripted` model with
  a fixed message grammar (section 8) drives every test.
- **Traps:** `submit` only exposes `ask_user` when a `ModelClient` is passed,
  so never use the bare `Model` function; never hold a `SessionWriter`
  between turns; `addTokens` requires a turn-level `tokenBudget`; the adapter
  isolation test runs `analyze --fatal-infos` with each family deleted, so
  every adapter import and reference in `lib/cli/providers.dart` must carry
  its marker; `SessionStore.create` rejects a store inside the workspace, so
  check before printing the prompt; Windows `SIGTERM` cannot be watched.
- **Done means:** every item in section 11.1 and 11.3 passes in CI, live
  results for at least one provider are recorded, and the manual platform
  pass (11.4) is recorded in the PR.
