# Pi and Harness interactive edit benchmark

## Baseline setup

- Run date `2026-12-06 UTC` on Apple Silicon mac-mini. Pi `1.8.0` from `@earendil-works/pi-coding-agent`. Harness CLI `0.3.0` built with Dart `3.13.2` at `ee4105c810a335a09044bdf708a93692596d0cae` (then-current `origin/main`). The fixture check used that Dart version as well.
- Each client worked in a fresh Git repository seeded from the same tracked tree at the pinned commit. Each had a separate session store. The fixture starts with a subtraction bug in `test/fixtures/phase3/calc.dart` and a failing check in `test/fixtures/phase3/check.dart`. Both clients opened their normal interactive terminal UI in a 110×24 POSIX PTY.
- Both made live requests through the same Squirrel gateway with the Anthropic Messages protocol and model ID `deepseek-flash`. Pi was launched with `--thinking off`, but the gateway still returned thinking for some responses. The two clients supply their own system prompts and tool schemas. The gateway's upstream model revision was unavailable.
- Harness used `--tier safe` with a fresh local config and no saved grants. Pi used a fresh agent directory with just the gateway definition. Flags were `--no-extensions --no-mcp --no-skills --no-prompt-templates --no-themes --no-context-files`, `PI_OFFLINE=1` for startup, and one explicit benchmark extension via `-e`. Credentials stayed in private local configuration. This report contains no raw session logs.

Pi has native in-turn steering. Its standard edit tool had no interactive proposed-diff approval or denial-reason prompt in this setup. The benchmark extension used the `tool_call` hook to display a path and the edit's old/new text via `ctx.ui.select` with **Allow once** and **Deny with reason**. Deny opened `ctx.ui.input` and returned `{block: true, reason}` to Pi. The hook restricted edits to the two fixture paths and allowed only the exact check command via Bash. It blocked one exploratory Bash call. The extension did not change steering or session behavior. The exact extension source had SHA-256 `91b6da17b6685490a32e84179d303d12a78f9c942efa9863154d0f0be7685997`. This is an extension-assisted Pi trial.

## Task and counting

Initial prompt

> Rename add to sum, fix the addition in test/fixtures/phase3/calc.dart, update test/fixtures/phase3/check.dart to test sum, and run dart test/fixtures/phase3/check.dart. Use edit tools for changes. Read calc.dart first.

During the first turn, type this message and press Enter

> Keep add(int a, int b) as a working public API.

Deny the first proposed change to `calc.dart` and give this reason

> Make add the canonical implementation and have sum delegate to add.

Inspect and approve the later per-file proposals, let the model run the check, exit, and reopen with `-c`. A PTY driver sent ordinary keys and observed the rendered terminal. Each printable character, Enter, arrow, or approval key counted as one keypress. It included the exit command in each PTY, and excluded shell launch arguments. Repeated instructions count user-submitted restatements of either intervention within the trial. Unintended edits count applied changes outside the two intended file edits or applied changes that remove the public `add` API. Inspection combined the Git diff, model and tool history, the first rejection's lack of a write, and the versions or text associated with the later approvals.

## Observations

One completed exercise per client is reported below. Pi had one launcher-detection retry before any provider request. Harness made three live attempts. The first driver incorrectly matched the word `PASS` in a source preview and did not finish the exercise cleanly. The second finished the check but lacked visible confirmation that the steering text entered the queue, and the driver timed out on exit. The third waited for the busy composer before typing the intervention and completed the full exercise. The counts are descriptive and too small to estimate parity, speed, or success rates.

| Observation | Pi with the benchmark extension | Harness at the pinned commit |
| --- | --- | --- |
| Steering | Showed the pending message and delivered it in the original turn after the current tool-call group. The model explicitly referenced it before revising `calc.dart`. | Showed the queued message during the first turn and sent it as a separate turn after the first completed. The second turn checked that `add` still worked. |
| Rejection reason and timing | The blocked tool result contained the reason. Pi still offered the independently gated sibling edit before asking the model to revise. | The first call finished denied. Harness prompted for the sibling edit before recording and applying the reason as steering. The later `calc.dart` proposal made `add` canonical and delegated from `sum`. |
| Approval and disk | The rejected rename did not write `calc.dart`. The two later approved replacements matched the final diff. | The rejected call never entered execution. The approved per-file diffs matched the final contents and both journaled write hashes matched disk. |
| Check and reopen | The tool returned `PASS`. Reopen displayed prior history. | The command returned `PASS` with exit status 0. Reopen displayed prior history. |
| Repeated user instructions | 0 | 0 |
| Terminal keypresses | 351 | 351 |
| Unintended applied edits | 0 | 0 |

The steering message and rejection reason both required keeping `add`, so the trials cannot isolate their influence on the final code. Their delivery order and the change requested by the reason were observable. The matching key counts depend on these specific responses, approval choices, and exit commands.

## Scope of the change

Harness now sends busy-turn Enter input through the runtime steering path. The transcript shows a pending state on durable receipt and a delivered state when the runtime applies the input to model context. A running tool can finish first. If the turn ends while steering is pending, the terminal returns the text to the composer. A rejected approval carries optional feedback in the tool result. The runtime skips the rest of that model response before asking the model to revise. An empty rejection sends a fixed no-reason status.

The approval summary lists other paths proposed in the same response. Only the active call has a validated diff and approval. Later calls can depend on files changed by earlier calls, and may have stale expected versions or fail validation. Listing their paths provides context while each call is validated and previewed in sequence. Repeated proposals for the same path use their own version checks and display the diff when they become current. Existing policy revalidation still rejects stale proposals. On crash recovery, Harness can re-present the pending call. Calls that never reached review can be proposed again by the model.

The post-change PTY tests use a deterministic model fixture to check the runtime and terminal behavior. The final paired live rerun is tracked in 1B.
