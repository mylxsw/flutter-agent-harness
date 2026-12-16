# Harness terminal agent

For a standalone binary, see [Install and release Harness](../../docs/distribution.md).

For a source install, run `dart pub global activate --source path packages/harness_cli` from the repository root. Add the pub cache bin directory to your PATH.

## First run

Run `harness init` for numbered setup prompts, or run `harness` in your project to open first-run setup in the full-screen UI.

1. Choose a saved connection, an official provider, or **Custom gateway**. For a gateway such as Squirrel, enter its base URL, protocol and connection name. Enter that gateway's API key when prompted. The terminal masks the key.
2. Choose a model from the connection's list or type a model ID. The first model becomes the default.

Choose **Local model** for Ollama or LM Studio. For a custom endpoint that accepts requests without authentication, press Enter at the key prompt. Use `harness --model scripted` for an offline demo. In the full-screen setup, Esc backs out and `L` switches languages when no locale is set.

### API keys

Harness saves entered keys in your user configuration file, one per connection. Use `harness config path` to find it. The file is replaced atomically and restricted to your account on write (mode `0600` on macOS and Linux, a private access rule on Windows). Treat the file as a secret and keep it outside Git. Harness refuses to save keys in a Git checkout.

Model discovery, verification and chat use that connection's key after restart. Config display, the model cache and session history omit the key. The setup menu does not look for credentials in your environment. Official provider entries use their official URLs. For any other address, configure its own connection.

An existing connection with an explicit `apiKeyEnv` reference can still read that variable. To replace it with a saved key, run `/connect NAME` in a session. After a chat authentication error, replace the key and send your message again.

### Model lists

A model is named `connection/model`, such as `anthropic/claude-sonnet-5-5` or `openrouter/qwen/qwen3-coder`. Lists are cached in the store (`models-cache.json`) and refreshed when older than a day. Context windows and prices are shown only when the endpoint reports them (OpenRouter, vLLM and Gemini do; OpenAI and Anthropic list IDs only), and `—` otherwise.

When a list cannot be fetched, harness says why and what to do:

| Result | What happens |
| --- | --- |
| No list endpoint (404/405, not JSON) | Type model IDs; the connection stops asking for a list. Ctrl+T (or typing `:protocol`) tries another protocol first |
| 401 (Gemini: 400) | Enter a replacement API key in the hidden prompt to retry. A rejected key is never saved |
| 403 | Either the key may not list models or it is the wrong key: type IDs or enter a different API key |
| Offline, 429, 5xx | The cached list is used, marked with its age; Ctrl+R retries |
| Empty list | Typed IDs; for Ollama, a hint to `ollama pull` first |
| Azure OpenAI (`*.openai.azure.com`) | Not probed: deployments are typed. Its `api-key` header is not supported yet |

Typed IDs can be checked with one short request each (at most 16 output tokens, with one tool definition so a model without tool calls is caught). That is billed, so it only happens when you choose **Check**; the default is **Skip**. A failed ID can be edited, removed or kept. If only streaming fails, streaming is turned off for that connection. Redirects are never followed, so a key only goes to its own connection's URL. For a local server, Ollama's `/api/show` supplies context lengths.

On start, a welcome card shows the workspace, git state, model, permission mode, and whether `AGENTS.md` or `CLAUDE.md` was loaded as project instructions. It also lists recent sessions in this directory.

## Diagnose the installation

Run `harness doctor` from a workspace after `harness init`. Use
`harness doctor --json` for one JSON object with `status`, `exitCode` and an
array of checks. Both formats return the same exit status.

| Exit | Meaning |
| --- | --- |
| 0 | Every applicable check passed. |
| 1 | Warnings only. Examples include missing Git or ripgrep, sandbox downgrade, offline model selection, or MCP discovery that needs trust or approval. |
| 2 | A check failed or the arguments are invalid. Check the indicated configuration, directory or connection. |

Doctor runs the same Seatbelt or bubblewrap self-test as a session. When
an enabled OS sandbox is unavailable, Harness reports the fallback and
continues in the selected permission mode. A missing ripgrep uses the
built-in Dart search fallback. The daemon row is reserved
for Phase 2 and has status `skipped`. Skipped rows do not change the exit code.

Doctor checks directory writability with temporary files. It leaves the config
and session store in place. The selected model receives one short completion
request that can incur a charge. Doctor initializes trusted MCP servers and
lists their tools when the selected model or profile’s permission mode and
workspace policy allow discovery.
When the policy asks for approval, the report directs you to the explicit
`harness mcp test NAME` command. Doctor does not invoke MCP tools. MCP entries
in the report use their positions in the sorted source list to keep names,
endpoints and credentials out of the report. Use `harness mcp list` for
source names and trust information.

Use `--workspace DIR`, `--config FILE` and `--store DIR` to check a different
workspace or installation. `--model CONNECTION/MODEL` or `--profile ALIAS`
checks a specific model without changing the default.

## Working

Type a task in plain language and press Enter. Each tool call appears as one row. Only failures show a few lines of output, and Ctrl+O expands all output and diffs. File edits and commands that need permission appear inline with a numbered diff:

- `1` allows once
- `2` allows for the rest of the session, when offered
- `3` denies and lets you tell the model what to do instead
- `e` opens the proposed change in `$VISUAL`/`$EDITOR` to read it in full

To attach a local image to the first new prompt, start Harness with
`harness --image screenshot.png`. Repeat `--image FILE` to attach more than one
image. Paths are relative to the directory where you start Harness. The
attachment is sent with the prompt to the configured model and stored in the
session for replay. Use a vision-capable model and PNG, JPEG, GIF, or WebP files
up to 5 MiB each.

The approval applies to the displayed call. When the same model response proposes edits to other files, the panel lists their paths as a preview of upcoming reviews. Each file gets its own diff and approval. Sequential edits to the same file are checked against the current version when their turn comes. If a file changes after approval, Harness rejects the stale proposal. On crash recovery, Harness reviews the interrupted call again and the model can propose any remaining edits.

The agent can search by literal text or regex and narrow results by path or a
file glob. Workspace search respects .gitignore and skips generated directories,
binary files, and files over 4 MiB. File glob results can be sorted by path or
newest modification time. An edit or deletion can reuse the last version read
in the same session. If the file has since changed, the agent must read it again
before proposing the new change.

Esc denies, or returns to the approval choices from an expanded diff. With option `3`, Enter sends the optional reason and Esc denies without it. A denial sends the remaining calls from that response back to the model as skipped so it can revise. The approval and reason prompts briefly ignore type-ahead. In line mode, use `r` to deny with a reason or `n` to deny immediately.

While a turn runs, press Enter to steer it. The conversation distinguishes steering queued in the runtime from steering added to model context. A running tool can finish first. If the turn ends before delivery, the text returns to the composer. Alt+Enter queues a separate follow-up on terminals that report the shortcut. ↑ edits that follow-up and Ctrl+U withdraws it. A shell command entered during a turn is queued for afterward. Esc or Ctrl+C interrupts the turn and keeps completed steps.

| Key | Action |
| --- | --- |
| Enter / `\` then Enter | send / new line |
| `/` | command palette (Tab completes) |
| `@` | reference a workspace file |
| `!cmd` | run a shell command; its output goes with your next message |
| `?` | key reference |
| Shift+Tab | cycle permission modes: default → acceptEdits → plan → bypassPermissions |
| Ctrl+O | expand tool output and diffs |
| Ctrl+R | search input history |
| Page Up / Page Down | scroll |
| Ctrl+C twice, `/exit` | quit (the session is saved) |

Commands include:

- `/model`: favorites, then every connection's models in one searchable list: the current connection first, then official services, gateways and local servers. Lists over 20 models fold until searched, and models released over a year ago fold under one row. Enter switches, Tab makes the highlighted model the default, Ctrl+F adds or removes a favorite, Ctrl+R refreshes the lists and → edits the model's context window, output limit, prices, alias, streaming, instructions file or its connection; → on a connection's title row opens that connection's address, protocol and API key. A model whose check answered shows *verified* and a hand-added one that was never checked *unchecked*; the mark is kept per connection and model, and changing the connection's address, protocol, key or streaming clears it. A search that matches nothing offers the text as a custom ID on the current connection, or "on another connection…" to choose one; Enter also adds it to the favorites, Ctrl+Enter uses it once. `/model WORDS` switches at once when one model matches and opens the list when several do.
- Ctrl+P switches to the next favorite and Shift+Ctrl+P to the previous one (where the terminal reports Shift); the status bar shows which.
- `/connect NAME` replaces that connection’s API key.
- `/connect` adds a gateway or local endpoint, then lets you check its models into the favorites (Space checks, Enter keeps them, Esc skips). The full upstream list is cached, but models the endpoint marks as taking no tool definitions, and embedding, speech or image models, are filtered out by default: the **Show all** row at the end of the list (or Ctrl+H, where the terminal reports it apart from Backspace) brings them in and folds them away again. In line mode, type `all`. `/provider NAME` opens `/model` at that connection.
- `/permissions [MODE]` opens the picker or sets a mode directly. Use ↑/↓ and
  Enter to apply a choice to the next turn or Esc to cancel. Mode names are
  case-sensitive: `default`, `acceptEdits`, `plan`, and `bypassPermissions`.
- `/sandbox` toggles OS sandboxing for subsequent turns in the current session.
- `/rules` (review or revoke saved permissions), `/new`, `/compact` and `/status`.
- `/compact` compacts immediately and reports the measured before/after context;
  `/compact inspect` only inspects it, while `/compact now` remains an alias for
  the immediate form. Automatic compaction starts at 80% of the model window
  by default and never exceeds the hard usable ceiling.
- `/usage` shows session token totals and breaks them down by connection, configured model and provider-reported model when those differ. It also estimates the current context against the window Harness uses for the selected model.
- `/resume` and `/sessions`.

Both terminal modes put a usage footer below a finished model-backed turn. It names the connection and model used for that turn, and shows the last conversation request's input context and the token counts reported across its attempts, including work before a pause. Session totals include reported retry and compaction usage. Cached input and cache writes are part of input tokens, and reasoning is part of output tokens. `—` means a counter was unavailable. `≥` means some requests omitted that counter.

Run `harness -c` to continue the latest session in this directory, or `harness --resume` to pick one with a preview. Use `harness providers`, `harness config path` and `harness config show` to inspect setup.

For scripts:

```sh
harness connect add openrouter --base-url https://openrouter.ai/api/v1 --key-env OPENROUTER_API_KEY
harness connect add corp --base-url https://llm.corp.example/v1 --key-env CORP_LLM_KEY --models gpt-4.1,qwen3-coder-plus --no-discovery
harness connect list
harness models [CONNECTION] [WORDS] [--refresh] [--json]
harness config set default openrouter/qwen/qwen3-coder
harness --model corp/some-new-id
```

For non-interactive initialization, pass a saved connection name or provide the environment reference explicitly with `harness init --non-interactive --provider … --model … --api-key-env VAR`. Use `--name` to create an alias.

### Dynamic subagent roles

Add `subagentRoles` to the user configuration to register local roles for
`task_dispatch`. Each role names a catalog model or alias. Add a model to
its connection's `models` list or give it a per-model entry when the endpoint
doesn't publish a catalog.

```json
{
  "subagentRoles": {
    "summarizer": {
      "model": "corp/qwen3-coder-plus",
      "description": "Summarize source evidence",
      "instructions": "Summarize the source and cite relevant file locations.",
      "thinkingLevel": "low",
      "tools": ["read_file", "list_dir"]
    }
  }
}
```

The dispatch tool advertises `subagent:summarizer` and its optional description.
Role names use lowercase letters, digits, underscores and hyphens, start with
a letter or digit, and are up to 32 characters. `coder` and `reviewer` are
reserved built-in roles. The optional thinking level is `off`, `low`,
`medium` or `high` and uses the selected adapter's reasoning settings.
Each role uses its model's output limit and prices. Set compatible prices
for any role that needs to run under a monetary budget.

A custom role has read-only local workspace access within the parent's
authority. The optional `tools` array further limits the tools advertised to
the model and available for execution. Use exact, case-sensitive names.
Omit the array to inherit the existing local tool set or use `[]` to expose
no tools. A name only takes effect when the parent and local executor both
provide it. Descendants inherit the filtered set, including any restrictions
on task delegation. Existing path and approval rules still apply.
Role instructions and task context go to the selected connection.
Each parent turn uses its selected model. Reattaching an unfinished role task requires
the original model configuration, instructions, thinking level, pricing and
effective tool set.

### Durable subagent sessions

Set `openSession: true` on a `task_dispatch` call for a registered local role
using `workspaceMode: "inherit_readonly"`. Save the returned
`subagentSessionId`. On a later parent turn, call `task_dispatch` with that ID,
the same target and effective permission mode, and the new prompt. Each
message has its own task ID. Supply a new `idempotencyKey` for each message and
reuse that key with the same arguments on retry. Use `task_wait` or
`wait: true` to wait for the task to finish or need intervention.

The session belongs to the opening parent session and, for a nested dispatch,
to the exact parent task. Follow-ups require the original role, model,
effective tools, permission mode and workspace. They use the current turn's
budget, deadline and policy. Sessions carry up to four successful text
replies, capped at 1,024 Unicode code points each after credential redaction.
Prompts, tool calls, tool results and other sessions' history are omitted.
Ask the role to include facts needed later in its reply.

A session accepts one active task at a time. Cancel a busy task by `taskId`
before closing its session, or wait until it settles. Call `task_cancel` with
only `subagentSessionId` to close an idle session. Closure survives restart.
Previously admitted requests keep their receipts. An interrupted task
follows the existing task recovery rules. A fresh message uses a new key and
can use the session's earlier successful replies. `task_message` continues to
steer active tasks or answer their pending questions.

## Non-interactive execution

```sh
harness exec --json 'Read README.md and summarize it'
printf '%s\n' 'Return raw JSON with a status field' | harness -p --schema result.schema.json
harness exec -c --permission-mode acceptEdits --sandbox --max-turns 6 --budget-usd 0.25 'Check the tests'
```

Pass the prompt as arguments or pipe it to stdin. Use `--` before prompt
arguments that start with a dash. `--session ID` selects a session in the
current workspace. `-c` selects the latest one. Both forms save the conversation
to the same session store as the interactive CLI.

With `--json`, stdout is newline-delimited JSON. Filter on `type` for
`session_started`, `turn_started`, `assistant_delta`, `tool_started`,
`tool_finished`, `usage`, `turn_finished` and `error`. Tool events share
a `toolCallId`. A denied tool can have a finish event without a start event.
Warnings, hook messages and error diagnostics go to stderr.

`--schema FILE` validates the final answer as JSON against a local JSON Schema.
Ask the model for raw JSON. Harness publishes the answer only after validation.
With `--json`, the successful `turn_finished.answer` contains the parsed value.

Exec and interactive sessions use the same permission modes. `default` asks
before writes and commands. `acceptEdits` permits workspace file creation,
edits and deletion and asks before commands. `plan` blocks writes and commands.
`bypassPermissions` skips approval prompts. Explicit deny rules apply in all
four modes. Exec exits with code 2 if a tool needs approval or is denied.

OS sandboxing starts enabled. Set `sandbox.enabled` in the config, or pass
`--sandbox` or `--no-sandbox` to override it. With the sandbox active, shell
commands can read host files and write in the workspace and their temporary
directory. Network access is restricted by default. When sandboxing is enabled
and unavailable, Harness prints a notice and continues with the same
permission settings.

`--max-turns` bounds model and tool iterations. `--budget-usd` takes a decimal
amount with up to six fractional digits. The selected model needs USD pricing
from the catalog or model settings. The offline scripted models use a fixed
test rate of $1 per million input or output tokens. Harness reserves estimated
cost before a request and checks actual usage when the provider reports it.

| Exit | Meaning |
| --- | --- |
| 0 | Success |
| 1 | Runtime, argument or schema validation failure |
| 2 | Approval required, policy denial or pre-hook denial |
| 3 | Interrupted by SIGINT or SIGTERM |
| 4 | Model turn or budget limit reached |

## Session hooks

Set `hooks` in your schema 2 user configuration to run commands at session
events in both interactive and exec modes. This example formats a fixed
workspace path after a tool invocation returns.

```json
{
  "schemaVersion": 2,
  "hooks": {
    "PostToolUse": [
      {
        "matcher": "write_file|edit_file",
        "command": "dart",
        "args": ["format", "--show=none", "--summary=none", "lib/main.dart"],
        "timeoutMs": 5000
      }
    ]
  }
}
```

`PreToolUse` runs before approval and execution. `PostToolUse` runs after a tool
has started and returned a result. Observer hooks may print ordinary command
output, which Harness captures. `Stop` runs when a turn finishes or pauses.
`Notification` runs when the turn starts, finishes or pauses. Commands run
from the workspace with the selected OS sandbox and a small environment.
Each command receives a separate temporary home and scratch directory.
`command` names an executable and `args` supplies its argv. `matcher` defaults
to `*` or accepts tool names separated by `|`. Each command has its own timeout.
After an interruption, Stop and the final Notification each have up to one
second to report cancellation. An interrupt during a terminal hook can stop
its command while the published turn outcome stays fixed.

A hook receives one redacted JSON event on stdin. Its stdout can be empty or
contain one JSON object with `decision`, `reason` and `message`. Use
`{"decision":"deny","reason":"Run the formatter first"}` to block a tool,
or use `"decision":"modify"` with an `arguments` object to replace the tool
arguments. Harness checks the modified arguments against the tool schema, policy
and sandbox before approval or execution. Pre-hook failures deny the call.
Post-tool, stop and notification failures produce diagnostics.

Projects can use the same `hooks` object in `.harness/hooks.json`. Run
`harness hooks list` to see its commands and fingerprint, then use
`harness hooks trust FINGERPRINT` to authorize that file for the current
workspace. Trust is stored in the user configuration outside the workspace.
Changing the project hook file requires a new fingerprint. Review the
executables and scripts referenced by a project hook before trusting it.

Dart hosts can pass `SessionHooks` from `lib/hooks.dart` to `Run` or
`DurableSession.submit` to receive lifecycle callbacks in-process.

### Configuration file

Schema 2 keeps connections, per-model settings, aliases and favorites apart. This example uses explicit environment references and a local endpoint. Enter keys through the hidden prompt.

```json
{
  "schemaVersion": 2,
  "defaultModel": "openrouter/qwen/qwen3-coder",
  "favorites": ["openrouter/qwen/qwen3-coder", "work"],
  "connections": {
    "openrouter": {"protocol": "openai", "baseUrl": "https://openrouter.ai/api/v1", "apiKeyEnv": "OPENROUTER_API_KEY"},
    "corp": {"protocol": "openai", "baseUrl": "https://llm.corp.example/v1", "apiKeyEnv": "CORP_LLM_KEY", "discovery": "off", "models": ["qwen3-coder-plus"]},
    "local": {"protocol": "openai", "baseUrl": "http://localhost:11434/v1"}
  },
  "models": {"corp/qwen3-coder-plus": {"contextWindow": 131072, "contextCompactionRatio": 0.8}},
  "aliases": {"work": {"model": "corp/qwen3-coder-plus", "permissionMode": "acceptEdits"}},
  "policy": {"defaultPermissionMode": "default"},
  "sandbox": {"enabled": true}
}
```

Set `policy.defaultPermissionMode` for all models, `permissionMode` on a model
or alias to override it, or `--permission-mode` for a single invocation.
`contextCompactionRatio` is a per-model or per-alias number from `0` to `1`;
the default `0.8` starts automatic compaction at 80% of the context window.
Use `1` to wait until the hard usable ceiling (which still reserves output and
safety margin). Use `0` to disable early compaction while retaining that hard
ceiling. The setting is shown by `/config` and `harness config show`.
The config supports schema version 2.

## Language

The interface is English or Chinese. It follows `ui.language` in the config (`auto`, `en` or `zh`), then `HARNESS_LANG`, then a `zh` locale in `LANG`/`LC_*`. Some CJK fonts draw ambiguous-width symbols (●, ·, ⇧) double-width, which can shift columns. A font such as DejaVu Sans Mono or one that treats them as single-width avoids that.

### External delegated tasks

A daemon can load an operator-managed `external-agents.json` from its private
session store. Start or restart the daemon after editing this file. Entries
are keyed by the task target.

```json
{
  "mcp:jobs": {
    "endpoint": "https://jobs.example.com/v1/jobs",
    "headerEnv": {"Authorization": "JOBS_AUTHORIZATION"},
    "messages": true
  },
  "cli:codex": {
    "protocol": "codex",
    "executable": "/opt/harness/bin/codex",
    "workspace": "/srv/harness/codex-work"
  },
  "acp:codex": {
    "executable": "/opt/harness/bin/codex-acp",
    "workspace": "/srv/harness/acp-work"
  }
}
```

Use `workspaceMode: "remote"` with a configured target in `task_dispatch`.
`wait: true` suspends the parent until it can act on the task. Keep each local
agent's workspace separate from the parent project. The daemon operator
controls the executable, arguments, workspace and agent policy. For a Harness
CLI child, use `protocol: "harness"` and set its model and separate session
store in `arguments`. Local CLI execution requires POSIX and Python 3.

The HTTP service accepts keyed `PUT`, status-only `GET`, and `DELETE` under
the configured endpoint. It must reserve keys atomically, reject conflicting
input, and retain cancellation tombstones. `messages: true` enables
`POST <key>/messages`. For ACP approval, read the pending option and its
request token from `task.status`, then call the daemon's `task.approve` RPC with
`sessionId`, `taskId`, `requestId` and `optionId`. A null option declines the
request. An ACP transport loss is surfaced as an intervention.

A paused parent can continue after a daemon restart. If the daemon stops after
the continuation was journaled and before the turn finished, session history
and reconnect events show an intervention with the original resume ID. An
uncertain model request is left for operator review. For external admissions,
a proven pre-reservation conflict can be retried after restart. An ambiguous
admission is reconciled by its existing key.


## Live tasks and schedules

Open `/tasks` in the TUI to see the current session's tasks and completed
results. The list refreshes every second and shows the countdown when a poll is
scheduled. Use Enter for approval details and artifacts. Press `x` or click
**Cancel task** to cancel the selected active task.

```sh
harness tasks --session ID
harness tasks status TASK_ID --session ID
harness tasks cancel TASK_ID --session ID
harness tasks approve TASK_ID REQUEST_ID OPTION_ID --session ID
```

Omit `OPTION_ID` to decline an external approval. The singular `harness task`
command remains available. Commands emit JSON and accept `--store DIR`.

On macOS and Linux, add a daemon-owned schedule with a fixed interval in
seconds and a maximum number of runs. Each fire starts a fresh unattended
read-only execution in plan mode, using the saved workspace and model or profile selection. The daemon reads the
configuration file at each fire. Results remain in their session journals. The schedule
record shows the next fire, run count, last exit status and latest session
ID. To read the latest result use `harness --session ID` with the same
workspace and store. Each result journal records its schedule and run number.
`schedule add` rejects per-execution options such as `--max-turns`,
`--budget-usd`, `--schema`, and `--sandbox` before it registers a job.

```sh
harness schedule add --every 3600 --max-runs 5 --workspace DIR "Summarize recent changes"
harness schedule list
harness schedule pause SCHEDULE_ID
harness schedule delete SCHEDULE_ID
```

Pausing or deleting a schedule stops future fires. Terminal closure leaves both
scheduled work and external task observation active in the daemon. See the
[local RPC contract](../../docs/harnessd-rpc-v1.md).
