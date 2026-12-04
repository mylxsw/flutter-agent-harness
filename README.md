# Flutter Agent Harness

A pure Dart runtime for adding tool-using agents to Flutter apps. The host supplies a model, tools, and an approval policy. Clients observe run events without managing the model loop.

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
