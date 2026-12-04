# Flutter Agent Harness

A pure Dart runtime for adding tool-using agents to Flutter apps. The host supplies a model, tools, and an approval policy. Clients observe run events without managing the model loop.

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
