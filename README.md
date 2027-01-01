# Flutter Agent Harness

A pure Dart runtime for adding tool-using agents to Flutter apps. The host supplies a model, tools, and an approval policy. Clients observe run events without managing the model loop.

## Embed the library

Import `package:flutter_agent_harness/harness.dart` and replace only the module
you need. Run [one custom Skill source](example/portable_skill.dart) with
`dart example/portable_skill.dart`, or run [an asynchronous session store](example/portable.dart)
with `dart example/portable.dart`. Both work offline. See [portable storage](docs/portable-storage.md)
for the default file implementations, optional extensions and recovery rules.

For extraction and other schema-validated responses, see
[structured output in the Flutter host guide](docs/flutter-host.md#generate-structured-output).

## Interactive CLI Quickstart

Install the terminal agent from the repository root with Dart 3.14.2.

```sh
dart pub global activate --source path packages/harness_cli
harness init
harness
```

Add the pub cache's bin directory to your PATH. During setup, select a connection and enter its API key at the hidden prompt. Harness saves the key for that connection in your private user configuration file. For an offline conversation, run `harness --model scripted`. Use `harness --plain` for line input. Piped input selects plain mode automatically.

You can start Harness from your home directory. On macOS and Linux the store
defaults to `~/.local/share/flutter-agent-harness/store` when `XDG_DATA_HOME`
is unset, and it can be inside the workspace.

To build a standalone executable from the repository root:

```sh
(cd packages/harness_cli && dart pub get --enforce-lockfile)
dart compile exe packages/harness_cli/bin/harness.dart -o harness
```

Run `make build` (or `make`) to write the native binary to `dist/harness`
(`dist/harness.exe` on Windows). Run `make install` to install it in
`~/.local/bin`, or set `INSTALL_DIR` to choose another directory.
The single executable includes the built-in daemon and runs without a Dart SDK
on the target machine.

With [BuildBerth](https://github.com/mylxsw/buildberth) on macOS or Linux,
`make build` and `make build-berth` use it by default. Clean worktrees with the
same commit, Dart SDK and build version reuse the compiled binary. With
indexed edits, BuildBerth versions that support `--worktree` build the current
sources and recompile on each run. Use `git add -N` to include new sources.
Both modes publish to the normal `OUT_DIR` and share locked Pub downloads
through `PUB_CACHE` (default `~/.pub-cache`).

Set `HARNESS_BUILDBERTH=0` to build directly in the checkout. CI, cross-compiles,
Windows, unavailable snapshot support, local Pub overrides, merge conflicts
and untracked files also use the native checkout. Indexed edits in a sparse
checkout and files marked skip-worktree or assume-unchanged also use the native checkout. Use an ignored or external
path for a custom `OUT_DIR` to keep subsequent builds eligible for reuse.

A daemon keeps the build it was launched from. When a command finds an idle
daemon from a different build, it stops that daemon and starts the new one, so
`make install` takes effect on the next command. Work in flight is never cut;
such a client asks for `harness daemon stop` instead.

Run `make dist` for a native archive and `dist/SHA256SUMS`, or set a target
with `make dist TARGET=linux-x64`. Run `make dist-all` to package the native
target and all Linux targets supported by Dart cross-compilation from your
host. Windows packaging uses Bash and `zip`. Run `make help` for all options.

See the [terminal agent guide](packages/harness_cli/README.md) for keys, permissions and session commands.

Use the [ACP v1 guide](docs/acp.md) to run Harness as an agent for an IDE or another ACP client.

The [local capability guide](docs/local-capabilities.md) covers Skill activation and stdio MCP discovery in the CLI.

The [controlled work item guide](docs/controlled-work-items.md) covers unique claims, independent review, and accepted results.

The [local task graph guide](docs/task-graphs.md) shows how to run a graph, verify its artifact handoffs and recover after interruption. The [strategy guide](docs/agent-strategies.md) covers supervisor, team, workflow and bounded swarm coordination.

## Project controls

In a terminal, `/permissions` opens a picker with the
current mode selected. Use ↑/↓ and Enter to select it or Esc to cancel. Use
`/permissions MODE` to set it directly. In the full-screen UI, Shift+Tab cycles
the four modes.
Use `/rules` to review or revoke saved rules and `/sandbox` to toggle OS
sandboxing for the session.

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
rejects symlinks under its project-memory directory. UTF-8 Markdown up to 64 KiB
is loaded at CLI startup, on `/new` and after a refresh, alongside the existing
workspace `AGENTS.md` or `CLAUDE.md`. Only the operator edits this file. The
low-level `harness memory` commands continue to manage session-scoped records.

See the [Flutter host integration guide](docs/flutter-host.md) for embedded sessions, provider options, live thinking, and MCP discovery.

Use [named agents](docs/named-agents.md) to run separate member sessions with
explicit model and capability settings.

## Durable CLI sessions

Run these commands from the repository root with Dart 3.14.2 and a POSIX shell. Fetch dependencies once with `dart pub get --enforce-lockfile`. The session commands below then run offline. Point `--workspace` at an existing project or use the small fixture below.

```sh
d=$(mktemp -d)
mkdir "$d/work"
printf 'Status: draft\n' > "$d/work/note.txt"
dart compile exe example/harness.dart -o "$d/harness" >/dev/null
h() { "$d/harness" "$@"; }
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
# Use the SDK executable for sandboxed commands. A Flutter launcher may
# otherwise try to update its installation cache from inside the sandbox.
cat >"$d/sdk.dart" <<'DART'
import 'dart:io';
void main() => stdout.write(File(Platform.resolvedExecutable).parent.path);
DART
sdk_bin=$(dart "$d/sdk.dart")
export PATH="$sdk_bin:$PATH"
cp -R test/fixtures/phase3 "$d/work"
dart compile exe example/harness.dart -o "$d/harness" >/dev/null
h() { "$d/harness" "$@"; }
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
turn --permission-mode acceptEdits --message 'replace a + b with b + a'

turn --permission-mode bypassPermissions --message 'run dart slow.dart' >"$d/long-turn" &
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

| Permission mode | Reads | Workspace file creation, edits and deletion | Shell and direct commands |
| --- | --- | --- | --- |
| `default` | Allow | Ask | Ask |
| `acceptEdits` | Allow | Allow | Ask |
| `plan` | Allow | Block | Block |
| `bypassPermissions` | Allow | Allow | Allow |

Set the mode with `--permission-mode MODE` or `policy.defaultPermissionMode`
in the config. The mode and saved rules apply independently of the OS sandbox.
Explicit deny rules take precedence in every mode. Path rules apply to the
file tools. Use a command or shell rule to control subprocess requests.

Harness enables OS sandboxing by default. Set `sandbox.enabled` to `false`
in the config or override it with `--sandbox` or `--no-sandbox`. With Seatbelt
on macOS or Bubblewrap on Linux active, commands can read ordinary host files
and write in the workspace and a per-command temporary directory. The sandbox
closes TCP and UDP egress by default. Local Unix sockets stay reachable only
inside the workspace and temporary directories; on macOS that includes the
per-user temporary directory where browsers create their process-singleton
socket (new entries are allowed there, existing ones stay read-only). A shell
call can request full network access with `network: true`. If the enabled
sandbox fails its startup probe or is unavailable, Harness shows a notice and
continues in the selected permission mode. On macOS the sandbox leaves
LaunchServices and code-signing services reachable, so commands can start
browsers and other GUI processes. A browser's own sandbox fails to initialize
under it, so it needs `--no-sandbox`; system apps that enforce launch
constraints, such as Calculator, may still be rejected by the kernel when
exec'd directly.

Use `run_command` for an executable and argument list or `run_shell` for shell
syntax. When offered, answer `y` to approve once, `s` for the session, or `a`
for the workspace. An allow rule binds the role and tool to a file path, a
resolved executable and argument prefix in a working directory, or an exact
shell command, working directory and network setting. Harness rechecks rules
before execution and file versions before replacement.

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
dart compile exe example/harness.dart -o "$d/harness" >/dev/null
h() { "$d/harness" "$@"; }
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

### Provider search and compatible gateways

`OpenAiResponsesClient`, `AnthropicClient`, and `GeminiClient` accept
`webSearch: true` to enable their native search tools alongside function
tools. The provider and model must support the selected native tool. Search
citations are exposed as `CitationReported` model deltas and collected in the
`citations` field of the runtime's model completion event; each entry contains
a `provider` and its original `data` (Gemini grounding metadata, OpenAI
annotations, or Anthropic citations). OpenAI Chat also exposes annotations
returned by compatible gateways, but does not configure a native search tool.

With `webSearch: true`, `AnthropicClient.stream` resumes a
[`pause_turn`](https://platform.claude.com/docs/en/build-with-claude/handling-stop-reasons#pause_turn)
up to three times per attempt, for both JSON and SSE. Each request reuses the
tools and appends the paused assistant content. Usage accumulates across the
requests. A fourth pause ends the attempt as incomplete (`pauseTurn`).

A null output limit omits the limit for OpenAI Chat, OpenAI Responses, and
Gemini. Anthropic retains its 8192 default; for compatible endpoints that do
not support `max_tokens`, use `omitMaxOutputTokens: true` with a null limit.
For compatible DeepSeek endpoints use `disableThinking: true` on Chat or
Anthropic to send `thinking: {type: disabled}` explicitly. These options are
opt-in because standard provider APIs differ. When using `ModelProfile.build`,
pass a factory closure to configure provider-specific constructor options.
Custom transports remain responsible for their own URL and network policy.
