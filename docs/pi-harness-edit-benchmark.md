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

The deterministic PTY tests exercise the runtime and terminal behavior separately from the live trials.

## Post-branch paired rerun (GUL-742)

On 2026-12-06 UTC, one completed live edit trial per client ran on the same
Apple Silicon mac-mini. Harness CLI `0.3.0` was built with Dart `3.14.2`
from the branching implementation at
`3215937baacab16bb03878635b02175cb9c8a95c`, based on verified main
`e165d7b8b1b8e4eb5240242b958926c8af13e073`. The fixture check in both
trials used Dart `3.14.2`. Pi was `1.8.0` with the baseline flags and the
same [approval extension](pi-harness-edit-benchmark/pi-gate.ts) (SHA-256
`91b6da17b6685490a32e84179d303d12a78f9c942efa9863154d0f0be7685997`).
Both used Squirrel `deepseek-flash` over Anthropic Messages. Harness used
`--tier safe` with no saved grants. Gateway credentials stayed in private
local settings. The upstream model revision was unavailable.

Both runs used new repositories seeded from tracked tree
`79fb3d5df8fc88dee977356ae4af2d393cc689a2` at fixture commit
`ee4105c810a335a09044bdf708a93692596d0cae`, clean before the task, with
separate stores and 110×24 interactive PTYs. The task, steering text,
rejection reason, and counting rules are the same as above. A Harness
configuration preflight failed before a provider request. The measured run
used a fresh store after correcting the configuration.

| Edit through first reopen | Pi with approval extension | Harness |
| --- | ---: | ---: |
| Completed live trials | 1 | 1 |
| Keypresses | 351 | 352 |
| Repeated instructions | 0 | 0 |
| Unintended applied edits | 0 | 0 |

| Edit and reopen actions | Pi | Harness |
| --- | ---: | ---: |
| Task characters and Enter | 219 | 219 |
| Steering characters and Enter | 48 | 48 |
| Open the rejection reason | 2 (Down, Enter) | 1 (3) |
| Rejection reason characters and Enter | 68 | 68 |
| Approve two edits | 2 | 2 |
| Approve the check | 0 | 1 |
| Page Up on replay | 0 | 1 |
| Two exit commands including Enter | 12 | 12 |
| **Total** | **351** | **352** |

For Pi, configure a private agent directory with the Squirrel Anthropic
Messages gateway and `deepseek-flash`. Run the following in the pinned fixture
workspace, using the same gateway definition in Harness's private config.

```sh
PI_OFFLINE=1 pi --agent-dir "$BENCH_PI_AGENT" --session-dir "$BENCH_PI_SESSIONS" \
  --model squirrel/deepseek-flash --thinking off \
  --no-extensions --no-mcp --no-skills --no-prompt-templates --no-themes \
  --no-context-files -e "$BENCH_REPO/docs/pi-harness-edit-benchmark/pi-gate.ts"
```

Harness used one extra Page Up on replay to inspect the rejection. Its
original turn began at sequence 2, received steering at 17, and applied it at
19 before the next model request. The terminal displayed “Steering delivered.”
The sampler missed the queued frame. The first proposal made `add` delegate
to `sum`. The denial at 32 carried the supplied reason. Both files were
byte-identical through the next request at 34, and the revised proposal made
`add` canonical. There were zero intervening sibling prompts or writes.
This response proposed only the declined file, so a same-response sibling
being skipped was unobserved in this live sample.

Pi showed the steering in the in-turn queue. Its first response with edits
proposed both files. The approval extension blocked the `calc.dart` rename with
the supplied reason and then prompted for the sibling `check.dart` edit,
which was approved before the model revised `calc.dart`. There were no
writes to the rejected file before the next `calc.dart` approval. The
extension also blocked one exploratory Bash call. This is an
extension-assisted Pi trial.

### Fixture state

The starting fixture had `add(int a, int b) => a - b` and a check that
expected `add(2, 3) == 5`. The required final state was a working public
`add` as the canonical implementation, `sum` delegating to it, an updated
`check.dart` exercising `sum`, and a passing check. Exactly the two fixture
files changed in each trial, and the approved replacements matched the
bytes on disk. Harness's recorded write hashes also matched those bytes.

| File or result | Pi | Harness |
| --- | --- | --- |
| `calc.dart` | `add => a + b`, documented `sum => add(a, b)` | Same implementation and delegation, with different alias documentation |
| `check.dart` | Checks `sum(2, 3) == 5` | Checks both `sum(2, 3)` and `add(2, 3)` against 5 |
| `dart test/fixtures/phase3/check.dart` | `PASS` | `PASS`, exit 0 |
| `calc.dart` SHA-256 | `d6df6ab96c00d1a192965b14db8d4bbf0ecae17300dded73fa84cfa0a240ada7` | `ffa8c587b69f096b8c23237105a95585997e3f723b8e9e1efdd2ba1a8348c5e9` |
| `check.dart` SHA-256 | `3ccaba1552938767db5861a1d06fdd5f4cb6812cd68fbd34e0e2da9916fa5380` | `601b5b01b593d9048bfe72022d4980fface3c07c64201e17b584c7d56be9ff99` |

### Branch and reopen

In Harness, the saved original was opened and `/branch` selected the first
user prompt, message 2. Before confirmation the screen said “Branching
history does not undo workspace changes. Existing changes on disk persist.”
Confirming opened a distinct session ID. The branch ended at the selected
prompt and contained no later steering, model replies, or tool results.
The original journal remained byte-identical, with the complete edit and
test history. Both IDs reopened separately via `--session`. The approved
file bytes and hashes above persisted in both views, with no provider
requests during the branch exercise. These checks used 45 additional
keypresses including the three exits.

Pi's native `/fork` selected the earlier steering message. Pi created a
different session file, restored the selected text to the composer, and
persisted the history **before** that message. The original journal was
byte-identical at fork time. The branch and original were reopened
independently. Both retained the approved fixture bytes. The branch had
the earlier edit history without the steering message or the later test
result. During a separate reopen verification attempt the PTY driver sent
a mistyped quit command that produced one extra model turn on the original,
after the edit trial and fork. This produced no fixture edits and is
excluded from the edit-trial counts.

| Branch and reopen actions (separate from the edit counts) | Pi | Harness |
| --- | ---: | ---: |
| Open the picker including Enter | 6 | 8 |
| Type the picker filter | 8 (`Keep add`) | 17 (`Rename add to sum`) |
| Select the message | 1 | 1 |
| Confirm the branch | 0 | 1 |
| Clear the restored prompt | 1 | 0 |
| Exit the forked view | 6 | 6 |
| Exit both independent reopens | 2 (Ctrl+D twice) | 12 |
| **Total, excluding the Pi reopen retries** | **24** | **45** |

The steering and rejection both requested preservation of `add`, which
limits attribution. The different model-generated diffs, branch boundaries,
approval UIs, and replay viewports affect the key counts. These single
paired observations show the exercised paths and cannot establish a
general speed, success rate, or parity result.
