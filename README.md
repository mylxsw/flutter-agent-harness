# Flutter Agent Harness

A pure Dart runtime for adding tool-using agents to Flutter apps. The host supplies a model, tools, and an approval policy. Clients observe run events without managing the model loop.

## Interactive CLI Quickstart

Install the terminal agent from the repository root with Dart 3.14.2.

```sh
dart pub global activate --source path packages/harness_cli
harness init
harness
```

Add the pub cache's bin directory to your PATH. During setup, select a connection and enter its API key at the hidden prompt. Harness saves the key for that connection in your private user configuration file. For an offline conversation, run `harness --model scripted`. Use `harness --plain` for line input. Piped input selects plain mode automatically.

To build a standalone executable from the repository root:

```sh
(cd packages/harness_cli && dart pub get --enforce-lockfile)
dart compile exe packages/harness_cli/bin/harness.dart -o harness
```

See the [terminal agent guide](packages/harness_cli/README.md) for keys, permissions and session commands.

The [local capability guide](docs/local-capabilities.md) covers Skill activation and stdio MCP discovery in the CLI.

The [local task graph guide](docs/task-graphs.md) shows how to run a graph, verify its artifact handoffs and recover after interruption.

## Project controls

In a terminal, `/permissions` lists `safe`, `semi_auto` and `YOLO` with the
current tier selected. In `safe`, file writes and commands ask for approval
by default. Use ↑/↓ to highlight a tier and press Enter once to apply it to the
next turn, including YOLO, or press Esc to cancel. You can also name a tier
directly, for example
`/permissions semi_auto`. Open **Saved permissions** to review or revoke a rule
or grant. Revocation asks for confirmation. `/rules` still lists saved
permissions, and Shift+Tab still asks before switching to YOLO.

Use `/skills` to inspect standard and configured Skills before activation.
See the [local capability guide](docs/local-capabilities.md) for precedence and consent.

Use `/memory` to open the project's `MEMORY.md` in your editor. Harness uses
`VISUAL`, then `EDITOR`, then `vi` on POSIX or Notepad on Windows. The command
prints the exact file path and loads saved edits after the editor returns.
`/memory show` displays the loaded snapshot. `/memory refresh` (also `reload`)
reads the file again, including after an edit or deletion. This follows the
editable project Markdown entry in [Claude Code](https://code.claude.com/docs/en/memory)
and the show and reload commands in [Gemini CLI](https://github.com/google-gemini/gemini-cli/blob/main/packages/cli/src/ui/commands/memoryCommand.ts).

Harness stores the file under `<store>/project-memory/<project-key>/MEMORY.md`.
The key hashes the canonical path of the nearest Git worktree root (including
submodules), or the workspace path outside Git. Subdirectories in a worktree
share the file. Separate worktrees and projects have their own files. Harness
requires a private store outside the project root and rejects symlinks under
its project-memory directory. UTF-8 Markdown up to 64 KiB is loaded at CLI
startup, on `/new` and after a refresh, alongside the existing workspace
`AGENTS.md` or `CLAUDE.md`. Only the operator edits this file. The low-level
`harness memory` commands continue to manage session-scoped records.

## Durable CLI sessions

Run these commands from the repository root with Dart 3.14.2 and a POSIX shell. Fetch dependencies once with `dart pub get --enforce-lockfile`. The session commands below then run offline. Point `--workspace` at an existing project or use the small fixture below. Keep the store outside the workspace.

```sh
d=$(mktemp -d)
mkdir "$d/work"
printf 'Status: draft\n' > "$d/work/note.txt"
h() { dart run example/harness.dart "$@"; }
id=$(h new --store "$d/store" --workspace "$d/work")
turn() { h send --store "$d/store" --id "$id" "$@"; }

turn --request-id find --message 'find references to draft'
h list --store "$d/store"
h show --store "$d/store" --id "$id"
turn --request-id edit --message 'replace draft with ready' --decision approve
turn --request-id edit --message 'replace draft with ready' --decision approve
turn --message report
cat "$d/work/note.txt"
```

The first turn records the path, contents and version returned by the workspace tools. The edit uses that evidence after the first CLI exits. Repeating the same request ID returns the recorded outcome. The file reads `Status: ready`. A fresh `replace OLD with NEW` task searches and reads the first matching file if the previous turn has no applicable read. Every new edit prompts for approval by default.

`events --after K` prints the original JSONL after sequence K. Use zero to start at the beginning. In a second terminal, substitute the store path and session ID printed or assigned above. Run the following while a send waits at an approval prompt.

```sh
dart run example/harness.dart events --store "$store" --id "$id" --after 0 --follow
# On reconnect, set k to the last complete sequence consumed.
dart run example/harness.dart events --store "$store" --id "$id" --after "$k" --follow --stop-after-run
dart run example/harness.dart cancel --store "$store" --id "$id" --request-id stop-1
```

One writer owns a session for the turn. Exit 6 means a writer is busy or the request is already active. Cancellation exits 3. Denial exits 2 and a version conflict exits 4. After a writer dies, `show` displays the durable history. A started write without a recorded result blocks further work in that session and other sessions in the store bound to the same workspace (exit 5). Inspect the reported versions and use `h resolve --store "$d/store" --id "$id" --call "$callId"` to record an observation. The outcome is `applied`, `notApplied`, or `diverged`, based on current bytes. A fresh turn and approval are required for another edit.

For a milestone 1 directory, use `h show --session "$legacy"` or `h events --session "$legacy"`. To continue, run `h send --session "$legacy" --workspace "$workspace" --message report` once. Later sends use the recorded workspace.

See [scoped long-term memory](docs/memory.md) for local session memory,
revision checks, and graph artifact imports.

### Live custom tasks

Set `OPENAI_API_KEY` locally, and optionally `OPENAI_BASE_URL` and `OPENAI_MODEL` as described under Optional OpenAI mode. Use the same session for both commands. Live mode sends the task and recorded conversation, including tool results, to the configured provider.

```sh
turn --model live --provider openai --request-id inspect-live \
  --message 'Find references to ready and read their surrounding text.'
turn --model live --provider openai --request-id edit-live \
  --message 'Use that evidence to propose changing the status to shipped.'
```

## First milestone

From a Dart CLI, ask an agent to find text in a workspace, read the matching file, and propose an edit. The user can approve or deny the write. After a restart, the CLI can show what happened without repeating the edit. The scripted demo exercises this path using real workspace tools.

| Increment | Acceptance example |
| --- | --- |
| Observe a run | A scripted model requests a file. The runtime passes the tool result back to the model and emits the final answer. An incomplete response never appears as a completed answer. |
| Explore a workspace | An agent can list directories, search text, and read matching lines. A read-only agent cannot acquire write access. Paths resolving outside its workspace are rejected. |
| Change a file | An approved write creates a file; an approved edit changes the expected version. Denial, cancellation before execution, or a stale version leaves the file untouched. |
| Recover a session | Reopening a session reproduces its recorded history. A completed write runs once. A write interrupted before its outcome was recorded is reported as unresolved. |
| Integrate a model | One real provider completes the same read-and-edit scenario through the CLI. Runtime tests use a deterministic model and require no credentials. |

Runs and tool calls need stable identifiers so future agents can exchange results without merging private histories. Additional model protocols, orchestration, shell execution, and Flutter bindings can build on this first end-to-end path.

## Run the offline CLI demo

Use Dart 3.14.2 and a POSIX shell from the repository root. Fetch locked dependencies once. The scripted runs and replay then work offline. Each sample has its own workspace and single-run session directory.

```sh
dart pub get --enforce-lockfile
sample=$(mktemp -d)
dart run example/demo.dart init --workspace "$sample/approved" --session "$sample/session-a"
printf 'y\n' | dart run example/demo.dart run --workspace "$sample/approved" --session "$sample/session-a"
cat "$sample/approved/note.txt"
dart run example/demo.dart replay --session "$sample/session-a"
cat "$sample/approved/note.txt"

dart run example/demo.dart init --workspace "$sample/denied" --session "$sample/session-b"
printf 'n\n' | dart run example/demo.dart run --workspace "$sample/denied" --session "$sample/session-b" || test "$?" -eq 2
cat "$sample/denied/note.txt"
dart run example/demo.dart replay --session "$sample/session-b"
cat "$sample/denied/note.txt"
```

Both runs list files, search for `draft`, read the matching note and display a full-file diff. The approved note reads `Status: ready` both times. The denied note reads `Status: draft` both times. Remove the `printf` pipeline to answer the prompt interactively. Enter `cancel` to cancel. Automation can pass `--decision approve`, `--decision deny`, or `--cancel-at-approval`. Exit codes are 0 for completion, 1 for error, 2 for denial, 3 for cancellation and 4 for a version conflict.

Replay only opens the session log. A write with a durable start and missing outcome is displayed as unresolved with the path and expected version. Inspect the file before deciding what to do.

## Optional OpenAI mode

Set `OPENAI_API_KEY` in the environment and optionally `OPENAI_MODEL` (default `gpt-4.1-mini`). Set `OPENAI_BASE_URL` to use an OpenAI-compatible HTTPS API. It defaults to `https://api.openai.com/v1`. Include any gateway or version prefix in the base URL. The adapter appends `/chat/completions` and accepts a trailing slash. Live mode sends the bearer key, task, tool arguments and tool results to the configured endpoint. Redirects return an error. Use a fresh sample.

```sh
live=$(mktemp -d)
dart run example/demo.dart init --workspace "$live/work" --session "$live/session"
dart run example/demo.dart run --workspace "$live/work" --session "$live/session" --model live --provider openai
cat "$live/work/note.txt"
```

## Runtime choices

One Dart package contains the provider-neutral run loop and separate local adapters. The host supplies a model, fixed tool set, approval callback, event log and optional cancellation token. The CLI and public `Run` have no default turn cap. Hosts can pass a positive `maxTurns` to `Run`; exhausting it records an incomplete run. Model callbacks receive tool names and JSON schemas. The runtime dispatches calls and obtains approval for writes. Hosts can supply `parentRunId` to record a parent on each child event. Root events omit this field. Sessions use opaque random 128-bit identifiers and newline-delimited JSON events. The local tools search literal UTF-8 text, reject symbolic links, and hash the original bytes with SHA-256. Edits replace the whole file with the submitted UTF-8 content. Use a disposable workspace under your control. Local version checks detect changes before replacement; they do not lock out unrelated processes writing concurrently.

## Development

Use test-driven development. Start with a failing test at the public entry point that describes an observable outcome. Confirm it fails for the intended reason, then introduce the smallest interface and implementation that make it pass. Refactor with the tests green.

For each test, identify the user-visible regression it catches and the relevant failure or boundary case. Deliver an increment only when the complete test suite passes. Keep all project files, examples, and contributor-facing text in English.

Run `dart format --output=none --set-exit-if-changed .`, `dart analyze --fatal-infos`, and `dart test`. CI runs these on Linux, macOS and Windows. The credentialed scenario is tagged `live` and skips when its key is absent.

## Coding agent and permissions

Run the following from the repository root with Dart on your PATH and package dependencies installed. The scripted model and the sample Dart check run offline. This POSIX shell example uses Python 3 to read JSON. The first command approval saves a rule for `dart check.dart` in the fixture workspace. The edit approval applies once.

```sh
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
cp -R test/fixtures/phase3 "$d/work"
h() { dart run example/harness.dart "$@"; }
id=$(h new --store "$d/store" --workspace "$d/work")
turn() { h send --store "$d/store" --id "$id" "$@"; }
rules() { h rules "$@" --store "$d/store" --workspace "$d/work"; }

printf 'a\ny\n' | turn --message 'fix calc.dart replacing a - b with a + b then run dart check.dart'
turn --message 'run dart check.dart' </dev/null
rules list
ruleId=$(rules list | python3 -c 'import json,sys; print(json.load(sys.stdin)["ruleId"])')
h policy simulate --store "$d/store" --workspace "$d/work" --tool run_command \
  --arguments '{"executable":"dart","args":["check.dart"]}'
rules revoke --rule "$ruleId"
code=0
turn --message 'run dart check.dart' --decision deny || code=$?
test "$code" -eq 2
printf 'y\n' | turn --tier semi_auto --message 'replace a + b with b + a'

turn --tier yolo --message 'run dart slow.dart' >"$d/long-turn" &
holder=$!
while ! grep -q '"type":"jobProgress"' "$d/long-turn"; do
  kill -0 "$holder" || exit 1
  sleep 1
done
h cancel --store "$d/store" --id "$id"
code=0
wait "$holder" || code=$?
test "$code" -eq 3
callId=$(python3 -c 'import json,sys; print(next(e["toolCallId"] for e in map(json.loads,sys.stdin) if e.get("type")=="jobSpawned"))' <"$d/store/$id/events.jsonl")
h policy explain --store "$d/store" --id "$id" --call "$callId"
h config --store "$d/store" --id "$id"
h capabilities
```

| Turn tier | Read files | Write or edit files | Run direct commands | Run offline shell in workspace |
| --- | --- | --- | --- | --- |
| `safe` (default) | Allow | Ask | Ask | Ask |
| `semi_auto` | Allow | Allow with verified sandbox | Ask | Allow with verified sandbox |
| `yolo` | Allow | Allow | Allow | Allow with verified sandbox |

The standalone CLI verifies macOS Seatbelt or Linux Bubblewrap with a kernel
write probe. Commands can write in the workspace and run offline by default.
The sandbox masks `~/.ssh`, `~/.aws`, `~/.gnupg`, and private Harness settings
and session data. Some SDK launchers update their installation on every run.
Use an already initialized SDK binary directly to run those tools offline
inside the workspace.

Use `run_command` for an executable and argument list or `run_shell` for
pipelines and redirection. Shell requests that enable network access or set a
working directory outside the workspace require one-time approval in every
tier. Writes remain confined to the workspace. When no verified sandbox is
available, the CLI shows a warning and asks for approval on each shell call.
Fallback shell syntax is limited to literal words, simple pipes and
redirections, with workspace path checks.

Deny rules and tool policy still apply. Answer `y` to approve once, `s` for this
session, or `a` for this workspace when offered. A workspace rule binds the role
and tool to a file path or a resolved executable, working directory and argument
prefix. Saved command approvals also bind to the sandbox mechanism and mode.
Approve a fresh command if its confinement changes or if its saved approval
predates confinement binding. Use `rules list --all` to inspect revoked rules.
An execution check reloads rules before each call. File replacements also recheck the expected
whole-file version.

Pass `background: true` to keep a job running through turn completion and
pause within the same process. Use `job_list`, `job_status` or `job_cancel` in
later turns. Harness stops the jobs when the session closes. Child processes
receive an allowlisted environment and closed stdin. Results include the
last 16 KiB per stream. The spool under `<session>/jobs/<jobId>/` retains the first
8 MiB per stream. POSIX cleanup targets the process group and Windows uses
best-effort tree termination. Descendants that detach from the group or lose
their Windows parent can escape cleanup.

## Native providers and long-running tasks

Run this offline demonstration from the repository root with Dart on your path. Each invocation opens the same JSONL session in a new CLI process. The background process owns the turn while the other clients submit input. Exit codes 7 and 8 indicate a budget pause and a pending question, respectively.

```sh
set -eu
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
cp -R test/fixtures/phase4 "$d/work"
h() { dart run example/harness.dart "$@"; }
id=$(h new --store "$d/store" --workspace "$d/work")
turn() { h send --store "$d/store" --id "$id" --model scripted-stream "$@"; }
wait_for() {
  n=0
  until grep -q "$1" "$2" 2>/dev/null; do
    n=$((n+1))
    [ "$n" -lt 180 ] || return 1
    sleep 1
  done
}

HARNESS_TEST_STEP_DELAY_MS=300 turn --show-deltas --message 'work 14 on note.txt' >"$d/active" &
pid=$!
wait_for '"type":"modelRequested"' "$d/active"
h send --store "$d/store" --id "$id" --steer --message 'focus on line 1'
h send --store "$d/store" --id "$id" --queue --message 'ask Proceed? options yes|no'
status=0
wait "$pid" || status=$?
test "$status" -eq 8
grep -q '"type":"textDelta"' "$d/active"
grep -q 'Worked 14 steps; steered: focus on line 1' "$d/active"
q=$(h questions --store "$d/store" --id "$id" | sed -n 's/.*"questionId":"\([0-9a-f]*\)".*/\1/p')
h answer --store "$d/store" --id "$id" --question "$q" --choice yes
h resume --store "$d/store" --id "$id" --model scripted-stream >"$d/answer"
grep -q 'Answer: yes' "$d/answer"

dart run tool/make_big_fixture.dart "$d/work/big.txt"
turn --context-window 6000 --max-output-tokens 512 --message 'bulk big.txt 30' >"$d/bulk"
h compaction list --store "$d/store" --id "$id" >"$d/compactions"
grep -q '"compactionCommitted"' "$d/compactions"
HARNESS_TEST_STEP_DELAY_MS=300 turn --message 'work 50 on note.txt' >"$d/cancel" &
pid=$!
wait_for '"type":"modelRequested"' "$d/cancel"
h cancel --store "$d/store" --id "$id"
status=0
wait "$pid" || status=$?
test "$status" -eq 3
turn --message 'recall focus on line 1' >"$d/recall"
grep -q 'Found at sequence' "$d/recall"

id=$(h new --store "$d/store" --workspace "$d/work")
status=0
turn --decision approve --max-output-tokens 256 --token-budget 6000 --message 'append 4 to log.txt' >"$d/append" || status=$?
test "$status" -eq 7
h usage --store "$d/store" --id "$id"
h resume --store "$d/store" --id "$id" --model scripted-stream --decision approve --add-tokens 20000 >"$d/resume"
printf 'line 1\nline 2\nline 3\nline 4\n' >"$d/expected"
cmp "$d/work/log.txt" "$d/expected"
```

Select a native endpoint with `send --model live --provider NAME`. Each adapter supports `--stream on` and `--stream off`. Use `--show-deltas` to display incremental text. The ordinary permission and approval rules apply to tools called by every provider.

| Provider | Credential | Model override | Base URL override |
| --- | --- | --- | --- |
| `openai` (Chat Completions) | `OPENAI_API_KEY` | `OPENAI_MODEL` | `OPENAI_BASE_URL` |
| `openai-responses` | `OPENAI_API_KEY` | `OPENAI_MODEL` | `OPENAI_BASE_URL` |
| `anthropic` | `ANTHROPIC_API_KEY` | `ANTHROPIC_MODEL` | `ANTHROPIC_BASE_URL` |
| `gemini` | `GEMINI_API_KEY` | `GEMINI_MODEL` | `GEMINI_BASE_URL` |

`dart test -t live` runs credentialed checks for configured providers. `dart test -t isolation` deletes one adapter family at a time in temporary checkouts and exercises the remaining endpoints. Interactive runs have no default turn cap. Explicit constraints include `--token-budget`, `--cost-budget` with `--price-table`, `--deadline`, `--time-limit`, and `--stall-repeat`.
