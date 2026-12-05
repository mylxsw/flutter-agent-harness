# Third Milestone Design: Coding Agent with Permission Boundaries

Status: architecture only. Nothing in this document is implemented yet. The
feature lands as one pull request on top of `main` at `930a5e5` (the second
milestone, `docs/second-milestone.md`). It is built test-first in the order of
section 13, starting from the failing end-to-end CLI acceptance test in
section 1.1.

Scope: pure Dart, no Flutter. The durable CLI session from milestone 2 becomes
a coding agent. It can run workspace-bound commands, and it is governed by an
explicit, explainable permission policy. Out of scope: OS-level sandboxing
(only reported, never provided), network transports, approvals answered from a
second client, Flutter bindings, and new model protocols.

## 0. Locked product decisions

These were confirmed by the product owner. The implementation must not alter
them, and review must reject any change that does.

1. **Three tiers, relaxed workspace write.**

   | Tier | `read` tools | `write` tools (`write_file`, `edit_file`) | `exec` tools (`run_command`) |
   | --- | --- | --- | --- |
   | `safe` (default) | allow | ask | ask |
   | `semi_auto` | allow | allow | ask |
   | `yolo` | allow | allow | allow |

   In every tier, explicit deny rules, out-of-workspace escapes and the explicit
   blocklist still deny. `yolo` removes prompts only.

2. **Workspace persistent rules ("Always allow in this workspace").**
   - Allowed scopes only: file read/write/edit by a normalized
     workspace-relative path or path prefix, and `run_command` by a fixed
     executable plus an exact argument prefix (for example `dart test`).
   - Wildcard, arbitrary or unscoped commands never get a persistent "always
     allow" offer.
   - The prompt shows the exact principal and role, the tool name and the
     resource scope that will be saved.
   - Rules persist across restarts. They can be listed, simulated or previewed,
     and revoked at any time.

3. **No OS sandbox means warn-and-run.** `run_command` still runs under the
   active tier. The effective configuration snapshot and the audit log record
   that OS-level isolation is unavailable and that only workspace and
   application-level guards are active. Application-level path checks are never
   described as OS isolation or as a sandbox.

## Terms

Terms from milestones 1 and 2 (store, session, turn, request id, cursor,
effect) keep their meaning. Two definitions change and several are new.

- **Effect**: a tool call whose side-effect class is `write` or `exec`. In
  milestone 2 only tools with a diff were effects.
- **Side-effect class**: `read`, `write` or `exec`. It is declared by
  `ToolMeta.sideEffect`.
- **Principal**: who asks for the call. In this milestone it is always
  `{kind: agent, role: <role>}`. The CLI role defaults to `coding`.
- **Tier**: `safe`, `semi_auto` or `yolo` (wire names). A tier applies to one
  turn. It is set by `send --tier` and defaults to `safe`. It is never
  persisted as a session default.
- **Verdict**: the policy result for one call: `allow`, `ask` (the call is
  paused for approval) or `deny`.
- **Grant scope**: what an approval covers. `once` covers this call only.
  `session` covers matching calls for the rest of this durable session,
  including later turns and restarts of the same session. `workspace` saves a
  persistent rule for this canonical workspace.
- **Rule**: a persistent `allow` or `deny` record in the rule store of one
  canonical workspace.
- **Policy home**: the directory that holds rule stores. It defaults to
  `<store>/policy` and can be set with `--policy-home`. It must be outside the
  workspace.
- **Fingerprint**: the SHA-256 of the canonical JSON of what an approval
  covers (section 2.6).
- **Job**: the process tree started by one `run_command` call.
- **Execution check**: the policy evaluation made immediately before
  `toolStarted`. It is the linearization point for every revocation race
  (section 2.6).

## 1. Observable CLI acceptance cases

Every row becomes a failing process-level test before implementation, as in
milestone 2. `$H` is `dart run example/harness.dart`. The model is
`--model scripted` (section 11) unless a row says otherwise. The tests check
only exit codes, stdout and stderr structure, `events.jsonl`, `rules.jsonl`,
job spool files, workspace bytes and process liveness.

### 1.0 Fixtures

`test/fixtures/phase3/` holds the workspace template that the acceptance tests
copy into a temporary directory `W`:

- `calc.dart`: `int add(int a, int b) => a - b;` followed by a final LF.
- `check.dart`: imports `calc.dart`. It prints `PASS` and exits 0 when
  `add(2, 3) == 5`. Otherwise it prints `FAIL: add(2, 3) = <value>` and exits 1.
  It uses no package dependencies, so `dart check.dart` runs offline without
  `pub get`.
- `slow.dart`: starts `slow_child.dart` with `Platform.resolvedExecutable`,
  writes `"<own pid> <child pid>\n"` to `pids.txt`, then prints `tick <n>` every
  200 ms forever.
- `slow_child.dart`: sleeps forever.
- `noisy.dart`: writes 200 000 bytes of numbered lines to stdout and 10 lines to
  stderr, then exits 3.

Tests run the CLI with `PATH` prefixed by the directory of
`Platform.resolvedExecutable`, so the bare executable `dart` resolves on every
CI platform. `S` is a store outside `W`, and the policy home defaults to
`S/policy`.

### 1.1 The first failing test: end-to-end coding scenario (K1)

`test/phase3_acceptance_test.dart` is the first commit of the pull request. It
runs these steps in order against one store and one workspace. Each step lists
its observable assertions.

| Step | Command and input | Then |
| --- | --- | --- |
| K1.1 | `$H new --store S --workspace W` | Exit 0. One session id `X` |
| K1.2 | `$H send --store S --id X --request-id k1 --message 'fix calc.dart replacing a - b with a + b then run dart check.dart'` with the default tier and `--decision prompt`. The test answers prompts on stdin | (a) The first call is `run_command {executable: dart, args: [check.dart]}`. The prompt block (section 8.3) names `Principal: agent (role: coding)`, `Tool: run_command@1 (exec)`, `Resource: command dart ["check.dart"] in cwd .`, `Tier: safe` and offers `[y] [s] [a]`. Its last line starts with `Approve this command?`. The test writes `a`. (b) `S/policy/workspaces/<sha256(W canonical)>/rules.jsonl` now holds one `ruleAdded` with `effect: allow`, `role: coding`, `tool: run_command`, `scope: {kind: command, executable: dart, argsPrefix: [check.dart], cwd: .}`. Then `approvalDecided{approved: true, grant: workspace, ruleId}` is appended to the session. (c) stderr contains the isolation warning (section 7.3) once. The command result is `{status: ok, exitCode: 1}`, and its `stdout` contains `FAIL`. (d) `search_text` and a ranged `read_file` (`startLine`/`endLine`) run without prompts. (e) `edit_file {oldText: 'a - b', newText: 'a + b', expectedVersion}` prints a unified diff, then a prompt whose last line starts with `Approve this change?`. The test writes `y`. (f) The second `run_command` runs **without a prompt**. Its `policyEvaluated{phase: proposal}` has `verdict: allow`, `deciding.code: ruleAllow` and that `ruleId`. The result has `exitCode: 0` and `PASS`. (g) The answer is `Check passed (exit 0)`. The CLI exits 0. `calc.dart` holds `a + b` and every other byte is unchanged |
| K1.3 | A new process: `$H send ... --request-id k2 --message 'run dart check.dart'` with stdin closed | Exit 0. No `approvalRequested` in turn 2. `policyEvaluated` cites the same `ruleId` for both the proposal and the execution phase. The answer is `exit 0: PASS` |
| K1.4 | `$H rules list --store S --workspace W` | Exit 0. One JSON line for the rule with `status: active`. Store and workspace bytes are unchanged |
| K1.5 | `$H policy simulate --store S --workspace W --tool run_command --arguments '{"executable":"dart","args":["check.dart"]}'` | Exit 0. One JSON line with `verdict: allow`, `deciding.code: ruleAllow` and the rule id. Nothing is written |
| K1.6 | `$H rules revoke --store S --workspace W --rule <ruleId> --request-id rv1` | Exit 0. One `ruleRevoked` is appended. `rules list` prints nothing, and `rules list --all` shows the rule with `status: revoked` |
| K1.7 | `$H send ... --request-id k3 --message 'run dart check.dart' --decision deny` | Exit 2. `approvalRequested` is present again. The result is exactly `{status: denied}`. No process is spawned: there is no `jobSpawned` in turn 3 |
| K1.8 | P1: `$H send ... --tier yolo --request-id k4 --message 'run dart slow.dart'`. The test waits until `W/pids.txt` holds two pids and at least one `jobProgress` is durable | `run_command` runs with no prompt. `toolStarted` carries `isolation: none`. `configSnapshot.command.osIsolation.available` is `false` |
| K1.9 | P2: `$H cancel --store S --id X --request-id c1` | P2 exits 0. P1 records `cancelRequested`, then `jobFinished{status: cancelled, cleanup: {remaining: 0}}` (on Windows `remaining` may be `unknown`, section 6.3), `toolFinished{result.status: cancelled}` and `runFinished{status: cancelled}`, and exits 3. Within 5 s, neither pid in `pids.txt` is alive (POSIX `kill -0`, Windows `tasklist /FI "PID eq <n>"`) |
| K1.10 | P1: `$H send ... --request-id k5 --message 'replace a + b with b + a'` in `safe`. At the edit prompt the test overwrites `calc.dart` with `int add(int a, int b) => a + b; // external\n` and then writes `y` | Exit 4. `toolFinished{result.status: conflict}`. `calc.dart` holds the external bytes exactly. No `toolStarted` exists for the edit |
| K1.11 | `$H show --store S --id X` and `$H events --store S --id X --after 0` | Exit 0. `events` is byte-identical to `events.jsonl`, and `show` renders every new event type by name |

After K1 passes, the scenario holds end to end. Sections 1.2 to 1.7 cover the
remaining branches.

### 1.2 Tiers and verdicts

| ID | Given | When | Then |
| --- | --- | --- | --- |
| T1 Safe equals milestone 2 | A2 of milestone 2, with no `--tier` | `send --decision approve --message 'replace draft with ready'` | The same file outcome and exit code as milestone 2. Every `read` call has `policyEvaluated{verdict: allow, deciding.code: tierDefault}`. `edit_file` has `verdict: ask`. The prompt's last line starts with `Approve this change?`. `configSnapshot.policy.tier` is `safe` |
| T2 Semi-auto write | A fresh session | `send --tier semi_auto --message 'replace draft with ready'` with stdin closed | Exit 0. No `approvalRequested`. `effectPreviewed{diff}` comes before `toolStarted`, and the diff is printed. `note.txt` holds `Status: ready` |
| T3 Semi-auto exec | T2 | `send --tier semi_auto --message 'run dart check.dart'` with stdin closed | Exit 2. `approvalRequested`, then `{status: denied}` (end of input is a denial, as in milestone 2). No `jobSpawned` |
| T4 Yolo exec | A fresh session | `send --tier yolo --message 'run dart check.dart'` | Exit 0. No prompt. The result has `exitCode: 1`, because the fixture fails. stderr has the isolation warning once. `configSnapshot.command.osIsolation` is `{available: false, mechanism: none, warning: <text>}` |
| T5 Yolo deny rule | `rules add --effect deny --tool run_command --command dart` (deny rules may omit `--args`) | `send --tier yolo --message 'run dart check.dart'` | Exit 2. `policyEvaluated{verdict: deny, deciding: {code: ruleDeny, ruleId}}`. The result is `{status: denied, reason: policy, code: ruleDeny, ruleId}`. No `jobSpawned` |
| T6 Blocklist | Any tier | `send --tier yolo --message 'run sudo true'` | Exit 2. `deciding.code: blocklisted`. No process is spawned |
| T7 Escapes | Tier `yolo` | `run_command` with `cwd: ..`, an absolute `executable`, an argument `/etc/hosts`, an argument `../../x` that climbs above the root, or `env: {PATH: ...}` (library-level tests with scripted calls) | Each result is `{status: rejected, reason: <code>}` with code `outsideWorkspace`, `invalidExecutable`, `argumentEscapesWorkspace` or `blockedEnv`. `policyEvaluated{verdict: deny}` has the same code. Nothing is spawned |
| T8 Unknown tier | — | `send --tier auto` | Exit 1 with `Choose --tier safe, semi_auto or yolo`. No event is appended |
| T9 Tier matrix | — | `policy simulate` for each tier with `read_file`, `edit_file` and `run_command` and no rules | The verdicts equal the table in section 0 exactly (nine rows, one test table) |

### 1.3 Grants, rules and the simulator

| ID | Given | When | Then |
| --- | --- | --- | --- |
| R1 Session grant | A fresh session in `safe` | Turn 1: `run dart check.dart`, answer `s`. Turn 2 in a new process: the same message with stdin closed | Turn 1 appends `grantRecorded{grantId, scope: session, ...}` before `approvalDecided{grant: session, grantId}`. Turn 2 has no prompt, and `deciding.code` is `sessionGrant`. `rules.jsonl` is unchanged |
| R2 Session isolation | R1 | A second session `Y` on the same workspace sends the same message with `--decision deny` | Exit 2. `Y` asked, because session grants never cross sessions |
| R3 Unscopable command | `safe` | `run sh -c 'echo hi'` | The prompt block lists only `[y]`, and the last line is `Approve this command? [y/N/cancel]`. If the test writes `a`, the CLI prints `Option not offered; denied.`, records `{status: denied}`, and writes no rule and no grant. Exit 2 |
| R4 Env overrides are once-only | `safe`, a library test with a scripted `run_command` that has `env: {CI: "1"}` | Approval prompt | `offers` is `[once]` only |
| R5 Rule add validation | — | `rules add --tool run_command --command sh --args '["-c"]'`, `--command dart --args '[]'`, `--path . --prefix`, `--path ../x`, `--path /abs`, and `--tool run_command --command ./tool.sh --args '["x"]'` | Each exits 1 with a reason naming the rejected scope. `rules.jsonl` is unchanged. The same scopes with `--effect deny` succeed, except the escaping paths, which exit 1 for deny rules too |
| R6 Dry run | — | `rules add ... --dry-run` | Exit 0. Prints the rule exactly as it would be saved, plus `wouldSave: true` and the simulated verdict for that scope. Nothing is written |
| R7 Duplicate add | Rule r1 is active | `rules add` with the same scope, or the same `--request-id` | Exit 0. Prints r1 with `duplicate: true`. No new record |
| R8 Revoke unknown or twice | — | `rules revoke --rule <unknown>`, then revoking r1 twice | Unknown exits 1 with `Unknown rule`. The second revoke prints the existing `ruleRevoked` with `duplicate: true` and exits 0. There is one `ruleRevoked` |
| R9 Workspace isolation | Rule in `W1` | Sessions on `W2`, on `W1/sub` (nested), and on a symlink to `W1` | `W2` and `W1/sub` ask, and simulate shows `matches: []`. The symlink canonicalizes to `W1` and matches, because it is the same workspace |
| R10 Collision | An allow rule and a deny rule both match | `policy simulate` | `verdict: deny`. `matches` lists both rules, the allow rule with `overriddenBy: <denyRuleId>`, and `deciding.code` is `ruleDeny` |
| R11 Specificity | An exact path rule and a prefix rule both allow | `policy simulate` | `deciding.ruleId` is the exact rule. If two prefix rules match, the longer prefix wins. If prefixes have equal length, the lower `sequence` wins |
| R12 Non-interactive preview | `safe`, no rules | `policy simulate --non-interactive --tool edit_file ...` | `verdict: ask, nonInteractive: denied` |
| R13 Hypothetical rule | — | `policy simulate --with-rule '<rule json>'` | The verdict includes the hypothetical rule, marked `hypothetical: true`. Nothing is written |
| R14 No policy home | A milestone 1 session used with `--session` and no `--store` or `--policy-home` | The approval prompt | `[a]` is not offered, and the snapshot shows `ruleStore: {available: false}`. `rules list --session <dir>` exits 1 with `Supply --store or --policy-home` |
| R15 Policy home inside workspace | — | `--policy-home W/.policy` | Exit 1 with `Choose a policy home outside the workspace`. Nothing is written |
| R16 Explain | K1 after K1.3 | `policy explain --store S --id X --call <toolCallId>` for the first and second commands | One JSON object per call (section 7.4). The first shows `proposal: ask`, `approval: {answer: workspace, ruleId}`, `execution: allow (approval)` and `outcome: ok`. The second shows `proposal: allow (ruleAllow, ruleId)`, `approval: null` and `execution: allow (ruleAllow)` |

### 1.4 Revocation and race conditions

Process tests use the test hook `HARNESS_TEST_HOLD_BEFORE=execution`. When it
is set, the lock holder creates `<session>/control/held-<toolCallId>` right
before the execution check and polls every 50 ms until the test deletes that
file. The hook is inert unless the variable is set, like
`HARNESS_TEST_EXIT_AFTER`.

| ID | Given | Between the proposal or approval and the execution check | Then |
| --- | --- | --- | --- |
| X1 Tier tightened while paused | `semi_auto`, a `run_command` prompt is pending | P2 runs `tier --store S --id X --set safe --request-id t1`, then the test answers `y` | The holder records `tierChanged{from: semi_auto, to: safe}`. The execution check records `policyEvaluated{phase: execution, stale: {cause: tierTightened}}`. The result is `{status: denied, reason: stale, cause: tierTightened}`. Exit 2. Nothing is spawned |
| X2 Rule revoked after allow | Rule allows the command. Hold is on | `rules revoke`, then release | `stale.cause: ruleRevoked`. Denied, nothing spawned, exit 2 |
| X3 Deny rule added | Hold, after a human `y` | `rules add --effect deny ...`, then release | `verdict: deny, code: ruleDeny`. The result is `{status: denied, reason: stale, cause: denyRuleAdded}` |
| X4 Session grant revoked | Allowed by a session grant. Hold | `rules revoke --store S --id X --grant <grantId>` (a control file while the turn is active), then release | `grantRevoked` is recorded by the holder. `stale.cause: grantRevoked` |
| X5 Cancel while held | Hold | `cancel`, then release | `toolFinished{cancelled}`, `runFinished{cancelled}`, exit 3. Nothing spawned |
| X6 External edit while held | `semi_auto` edit. Hold | Overwrite the target file, then release | `{status: conflict}`, exit 4. The external bytes are kept |
| X7 Symlink swap while held | POSIX, `semi_auto` edit of `a`. Hold | Replace `a` with a symlink to an outside file, then release | `{status: rejected}`, exit 1. The outside file is unchanged |
| X8 Workspace executable changed (POSIX) | `safe`, approved `./tool/run.sh` (a workspace executable, `once`). Hold | Modify `tool/run.sh`, then release | `stale.cause: fingerprintChanged`, because the fingerprint includes the executable's SHA-256 |
| X9 Revoke after the linearization point | A rule allows. `HARNESS_TEST_EXIT_AFTER` is unset. The test revokes the rule once `policyEvaluated{phase: execution}` is durable | — | The started command still runs to completion: revocation never interrupts a started effect, as with cancellation of writes. The next matching call asks |
| X10 Loosening does not auto-approve | `safe`, a command prompt is pending | `rules add` allowing that exact command, then the test answers `n` | `{status: denied}`. A human denial is final for that call |
| X11 Late approval | A prompt is pending | `cancel`, then the test writes `y` | Same as milestone 2 C1: there is no `approvalDecided` and no `toolStarted` |
| X12 Concurrent rule writers | — | Two processes run `rules add` for different scopes at the same moment, and two others race to add the same scope | `rules.jsonl` sequences are gapless. Both different scopes are present. The identical scope is present once, and the other writer prints `duplicate: true` |
| X13 Tool version and role (library) | `Run` with a `PolicyGate` whose registry returns `run_command@2.0.0` at the execution check after an approval made at `1.0.0`. Separately, a binding whose role differs | — | `stale.cause: fingerprintChanged` in both cases |

### 1.5 Precision file tools

Unit-level rows are called directly on `Workspace` tools. Process-level rows use
the scripted grammar.

| ID | Case | Then |
| --- | --- | --- |
| F1 `list_dir` pages | A directory with 1203 entries, `limit: 500` | Page 1 has 500 sorted entries, `total: 1203`, `hasMore: true` and a `nextCursor`. Following cursors returns 500 and then 203 entries, and `hasMore: false` with no `nextCursor` on the last page. The concatenation equals the full sorted list |
| F2 `list_dir` defaults | No `limit` | Up to 500 entries, so milestone 1 and 2 results are unchanged for small directories. `entries` stays a list of strings |
| F3 `list_dir` stability | Insert `a0` before the cursor between pages | No entry is repeated or skipped among entries that existed before the first page. `total` reflects the current scan |
| F4 Bad cursor | A cursor from another path, a tampered cursor, or a cursor for another tool | `rejected` with reason `invalidCursor` |
| F5 `search_text` pages | 450 matches, `limit: 200` | Pages of 200, 200 and 50, ordered by `(path, line)`, with `total: 450`. `searched` lists every file searched, as before. Non-UTF-8 files are listed in a new `skipped` field |
| F6 `search_text` in one file | `path` is a file | Searches only that file. In milestone 2 this rejected, so this is additive |
| F7 Long lines | A matching line of 5000 characters | `text` has the first 500 characters and `truncated: true` |
| F8 `read_file` whole | No range | `{path, content, version}` exactly as before |
| F9 `read_file` range | `"a\r\nb\nc"`, `startLine: 2, endLine: 3` | `content: "b\nc"`, `startLine: 2`, `endLine: 3`, `totalLines: 3`, `hasMore: false`, and `version` is the whole-file SHA-256. Concatenating the ranges 1–1, 2–2 and 3–3 reproduces the bytes exactly, including `\r` |
| F10 Range bounds | `endLine` beyond the end | Clamped, with `hasMore: false`. `startLine > max(totalLines, 1)`, `startLine < 1`, or `endLine < startLine` is rejected with `invalidRange` |
| F11 Large file | Larger than 4 MiB with no range | `rejected` with reason `fileTooLarge` and `totalBytes`. A range read of the same file succeeds |
| F12 `write_file` create | No `expectedVersion` | Create-only, exactly as before. An existing path gives `conflict` |
| F13 `write_file` overwrite | `expectedVersion` equals the current version | The whole file is replaced atomically (temporary file and rename). On a mismatch or a missing file, `conflict` |
| F14 `edit_file` legacy | `{path, expectedVersion, content}` | Byte-identical behavior and diff to milestone 2. `newline_diff_test` is unchanged |
| F15 `edit_file` targeted | `{path, expectedVersion, oldText, newText}` with one occurrence | `{status: ok, version, replacements: 1}`. The diff is a unified diff with 3 lines of context |
| F16 Ambiguous or missing | Two occurrences, or none | `rejected` with `{reason: ambiguousMatch, count: 2}` or `{reason: noMatch}`. No approval prompt, and the file is unchanged |
| F17 `replaceAll` | `replaceAll: true` with 3 occurrences | `replacements: 3` |
| F18 Invalid edit | Both `content` and `oldText`, empty `oldText`, `oldText == newText`, or no `expectedVersion` | `rejected` with reason `invalidArguments` or `noChange` |
| F19 External edit, semi_auto | A library `Run`: the model reads, the test mutates the file, the model edits | `conflict` without a prompt. The external bytes are kept |
| F20 Crash during a targeted edit | `HARNESS_TEST_EXIT_AFTER=toolStarted` and `effectApplied` | `show` prints `Unresolved write` with the expected version and the **recorded** `proposedVersion` (from `toolStarted`, not computed from `content`). `resolve` classifies `applied`, `notApplied` or `diverged` as in milestone 2 |

### 1.6 `run_command` and jobs

| ID | Case | Then |
| --- | --- | --- |
| J1 Short command | `yolo`, `run dart check.dart` | `toolStarted`, then `jobSpawned{jobId, pid, cleanupMethod}`, then `jobFinished{status: exited, exitCode: 1, durationMs}`, then `toolFinished{result: {status: ok, exitCode: 1, stdout, stderr, stdoutBytes, stderrBytes, stdoutTruncated: false, stderrTruncated: false, durationMs, jobId}}`. The turn exits 0, because a nonzero exit code is evidence, not a harness error |
| J2 Large output | `run dart noisy.dart` | The result `stdout` is the last 16 384 bytes, with `stdoutTruncated: true`, `stdoutBytes: 200000` and a `notice` naming `job_status`. `<session>/jobs/<jobId>/stdout` holds all 200 000 bytes. `job_status {jobId, stream: stdout, offset: 0, limit: 65536}` returns the first 65 536 bytes and `nextOffset` |
| J3 Spool cap | Output beyond 8 MiB per stream | The spool keeps the first 8 MiB. `droppedBytes` counts the rest, and the result tail is still the true last 16 KiB |
| J4 Timeout | `timeoutMs: 1000` on `slow.dart` | `jobFinished{status: timedOut, cleanup.remaining: 0}`. The result is `{status: timedOut}`. Both fixture pids are gone |
| J5 Cancel | K1.8 and K1.9 | As specified there |
| J6 SIGINT and SIGTERM (POSIX) | SIGINT or SIGTERM to P1 during `slow.dart` | The same records as J5. Exit 3. Both pids are gone |
| J7 Background job | `start dart slow.dart` (section 11) | The first result is `{status: running, jobId}`. `job_status {jobId, waitMs: 1000}` returns `running` with byte counts. When the turn ends (the test sends `cancel`, or the scripted grammar stops), `jobFinished{status: turnEnded}` comes **before** `runFinished`, and both pids are gone |
| J8 `job_cancel` | A running background job | `job_cancel {jobId}` is allowed in every tier with `deciding.code: ownJob`. The result is `{status: ok, job: {status: cancelled, cleanup}}`. A job id from another turn or session is rejected with `unknownJob` |
| J9 Progress | `slow.dart` for 5 s | At most one `jobProgress{jobId, elapsedMs, stdoutBytes, stderrBytes, lastLine}` per second after the first 2 s. `events --follow` in P2 prints them while the job runs. `lastLine` is at most 200 characters |
| J10 Stdin | A command that reads stdin | It receives end of input immediately and never blocks on the harness's stdin |
| J11 Not found | `run nonexistent-tool` | `rejected` with reason `executableNotFound`, before any prompt. Nothing is spawned |
| J12 Environment | The parent has `OPENAI_API_KEY=sk-fixture-secret` and `FOO=bar` | The child sees neither, unless `--pass-env FOO` is given, which makes `FOO` visible. `OPENAI_API_KEY` passes only if it is named explicitly. The secret value never appears in `events.jsonl`, `rules.jsonl`, spool metadata or stdout. Spool output written by the command itself is the command's business |
| J13 Crash while running | `HARNESS_TEST_EXIT_AFTER=jobSpawned` on `slow.dart` | Exit 99. `show` prints `Unresolved command: dart ["slow.dart"] (pid <n>, alive)`. The next `send` exits 5. `resolve --call <id>` records `toolReconciled{result: {status: unknown, reconciliation: commandUnknown, processAlive: true}}` and does not kill. On POSIX, `resolve --call <id> --terminate` verifies the process identity (section 6.6), kills the group, and records `terminated: true, cleanup.remaining: 0`. On Windows `--terminate` exits 1 with `Process identity cannot be verified on Windows` |
| J14 Windows batch | Windows only: an executable that resolves to `.bat` or `.cmd` | It is offered only `once`. Arguments containing any of `& \| < > ^ % "` or a newline are rejected with `unsafeBatchArgument` |

### 1.7 Compatibility

| ID | Given | Then |
| --- | --- | --- |
| E1 | `example/demo.dart` | Byte-identical file. `test/demo_test.dart` passes unmodified |
| E2 | Every milestone 2 test file | Passes unmodified. In particular, the denial result stays exactly `{status: denied}` (`session_acceptance_test` prints it). The `edit_file` result keeps `status` before `version` (`compat_acceptance_test` matches `{status: ok, version:`). The write prompt's last line still starts with `Approve this change?`. The `HARNESS_TEST_EXIT_AFTER` points still exit right after the named event |
| E3 | A session log written by milestone 2 | `show`, `events` and `send` work. Missing `policyEvaluated` or `configSnapshot` events are not an error. Legacy `toolStarted` events without `sideEffect` are classified by name (`write_file` and `edit_file` are `write`) |
| E4 | A milestone 1 log with `--session` | As in milestone 2 E3, plus R14 |
| E5 | `demo.dart replay` on a milestone 3 session | Exit 0. New event types print by name |
| E6 | A library `Run` without `policy:` | `LegacyPolicyGate` (section 4.1). The event sequence is identical to milestone 2: no `policyEvaluated`, `configSnapshot` or `effectPreviewed` events, and tools with a diff ask |

### 1.8 Exit codes

No new codes. The milestone 2 meanings are kept: 0 completed, 1 error or
rejected, 2 denied (by a human, a policy or a stale approval), 3 cancelled, 4
conflict, 5 blocked by an unresolved effect (now including commands and
background jobs), 6 busy, and 99 the test hook. A command's own nonzero exit
code, `timedOut` and `running` do not change the turn's exit code. The new
commands `rules`, `policy`, `config`, `tier` and `capabilities` exit 0 on
success and 1 on error.

## 2. Policy model

### 2.1 Evaluation order

`PolicyEngine.evaluate(query)` is pure: it does no I/O and reads no clock. It
evaluates these steps in order. The first step that yields `deny` decides. Then
the first step that yields `allow`. Otherwise the verdict is `ask`.

| Step | Source | Possible outcome | Reason code |
| --- | --- | --- | --- |
| 1 | Resource resolution failed (path escape, symlink, invalid arguments, unknown executable) | `deny`. The result is `rejected`, as in milestone 1 | `outsideWorkspace`, `invalidArguments`, `invalidExecutable`, `executableNotFound`, `argumentEscapesWorkspace`, `blockedEnv`, `unsafeBatchArgument` |
| 2 | Host blocklist (`exec` only) | `deny` | `blocklisted` |
| 3 | Active workspace deny rules that match | `deny` | `ruleDeny` |
| 4 | Built-in exemption: `job_cancel` or `job_status` on a job owned by this session | `allow` | `ownJob` |
| 5 | Active session grants that match | `allow` | `sessionGrant` |
| 6 | Active workspace allow rules that match | `allow` | `ruleAllow` |
| 7 | Tier matrix (section 0) by side-effect class | `allow` or `ask` | `tierDefault` |

Every step that matched is listed in `reasons`. `deciding` names the step that
produced the verdict. A deny rule always overrides an allow rule or grant,
whatever their specificity (R10). Among several allow matches, the deciding one
is the most specific (R11): an exact path, then the longest path prefix, then
the lowest `sequence`. Command rules are ordered by the longest `argsPrefix`,
then the lowest `sequence`.

`nonInteractive` in the decision is what a host without an approver records:
`allow` stays `allow`, `ask` becomes `denied`, and `deny` stays `denied` or
`rejected`.

### 2.2 Matching

- **Workspace**: rules are stored per canonical workspace root (the result of
  `resolveSymbolicLinksSync`). A rule for `W1` never applies to `W2`, including
  when `W2` is nested inside `W1` (R9).
- **Role**: an allow rule or grant matches only its exact role. A deny rule
  with no role matches every role.
- **Tool**: an allow rule matches only its exact tool name and the same major
  version (`toolMajor`). A deny rule with no tool or no major matches any.
- **Path scope**: `exact` compares the normalized workspace-relative path with
  `/` separators. `prefix` must end with `/` and matches paths that start with
  it, so the prefix `lib/` does not match `library.txt`. Allow matching is
  case-sensitive on every platform, which fails closed. Deny matching folds
  case (`toLowerCase()`) on macOS and Windows, because those file systems are
  usually case-insensitive and a deny rule must not be bypassed by `Secrets/`
  versus `secrets/`. On Linux deny matching is case-sensitive. Unicode
  normalization is not applied (a named limit).
- **Command scope**: the call matches when (a) the resolved absolute executable
  path equals the rule's `resolved` path (case-insensitive on Windows and
  macOS), (b) the call's `args` start with `argsPrefix`, token by token and
  exactly, (c) `cwd` equals the rule's `cwd`, and (d) the call has **no** `env`
  overrides. There is no wildcard syntax: `*` and `?` are literal characters.
  If `PATH` now resolves the executable somewhere else, the rule does not match
  (fail closed), and simulate reports `executableResolutionChanged`.
- **Any scope**: allowed for deny rules only (`{kind: any}`), and it matches
  every resource of the selected tool or tools.

### 2.3 Scopability: what can be saved

`PolicyEngine.offeredScope(tool, resource)` returns either a `RuleScope` or an
`Unscopable(reason)`. Both the `session` and the `workspace` offer use it, so
the prompt offers both or neither. `rules add --effect allow` applies the same
checks.

| Resource | Offered scope | Unscopable when |
| --- | --- | --- |
| A file tool on path `p` | `{kind: path, match: exact, path: p}` | Never, for valid paths. `rules add --prefix` may save `dir/`, but not the root (`.`, `./` or an empty prefix): "Use --tier semi_auto instead" |
| `run_command` | `{kind: command, executable, resolved, argsPrefix: <all call args>, cwd}` | (1) `argsPrefix` is empty. (2) The executable basename, without `.exe`, is in the launcher set: `sh`, `bash`, `zsh`, `dash`, `ksh`, `fish`, `csh`, `tcsh`, `cmd`, `powershell`, `pwsh`, `env`, `xargs`, `nohup`, `nice`, `timeout`, `time`, `watch`, `script`, `busybox`. (3) Any prefix token is an inline-code flag: `-c`, `-e`, `--eval`, `--exec`, `-Command`, `-EncodedCommand`, `/c`, `/C`, `/k`, `/K`. (4) The executable is inside the workspace (`./gradlew`, `tool/run.sh`), because the agent can rewrite it. (5) On Windows, it resolves to `.bat` or `.cmd`. (6) The call has `env` overrides |
| `job_status`, `job_cancel` | — | Always. They are covered by `ownJob` |

Deny rules may use any scope that does not escape the workspace, including
`{kind: any}` and an executable with an empty prefix.

### 2.4 Blocklist

Built-in default: `sudo`, `su`, `doas`, `pkexec`, `runas` (compared by basename
without extension, case-insensitive on Windows). A host extends it with
`--block a,b`. The blocklist is listed in the configuration snapshot. It
applies to the direct executable only. It is not a security boundary against
indirection such as `sh -c 'sudo ...'`, and the snapshot says so in
`policy.blocklistNote`.

### 2.5 Grant scopes

| Answer | Records | Lifetime | Revoke |
| --- | --- | --- | --- |
| `y` / `approve` → `once` | `approvalDecided{approved: true, grant: once}` | This call | Not needed |
| `s` → `session` | `grantRecorded{grantId, role, tool, toolMajor, scope}`, then `approvalDecided{grant: session, grantId}` | Until revoked, in this session only | `rules revoke --id X --grant <grantId>`. While a turn is active, this goes through `control/revoke-<grantId>-<sha256(requestId)>.json`, which the holder consumes and records as `grantRevoked` |
| `a` → `workspace` | `rules.jsonl`: `ruleAdded` (durable first), then the session: `approvalDecided{grant: workspace, ruleId}` | Until revoked, across sessions and restarts | `rules revoke --rule <ruleId>`. It needs no session lock |
| `n`, empty or other input → deny | `approvalDecided{approved: false}`, and the result `{status: denied}` | — | — |
| `cancel` | `cancelRequested`, as in milestone 2 | — | — |

If a crash happens between `ruleAdded` and `approvalDecided`, a rule exists with
no session record. The rule carries the provenance (`sessionId`, `toolCallId`),
so `rules list` shows it and it can be revoked. The reverse order would record
an approval that cites a rule that does not exist, so it is rejected.

### 2.6 Re-evaluation, staleness and the linearization point

For every call that passes the proposal phase, the holder performs the
execution check **immediately** before `toolStarted`, in this order, with no
`await` between steps 4 and 7:

1. Poll `control/`: cancel, tier, and grant-revocation files are recorded as
   events (`cancelRequested`, `tierChanged`, `grantRevoked`).
2. If the test hook `HARNESS_TEST_HOLD_BEFORE=execution` is set, wait for
   release, then repeat step 1.
3. If cancelled, record `toolFinished{cancelled}` (milestone 2 behavior).
4. Reload the rule set for the workspace. This is lock-free and reads committed
   lines only.
5. Resolve the resource again: path containment and symlinks, executable
   resolution, and the SHA-256 of a workspace executable. Recompute the
   fingerprint.
6. Evaluate again, and compare with the binding of the proposal or approval.
7. Append `policyEvaluated{phase: execution, verdict, deciding, stale?}`. That
   line is the linearization point. Then run `validate` (version conflict),
   `beforeEffect`, and append `toolStarted`.

**Fingerprint**: `sha256(canonicalJson({workspace, role, tool, toolVersion,
resource, argumentsSha256}))`. Canonical JSON has sorted keys and no
whitespace. `resource` is the resolved `ResourceScope.toJson()`, including the
resolved executable path, `cwd`, `env` and, for workspace executables, their
SHA-256.

**Binding**: recorded in `approvalRequested`, or in `policyEvaluated{phase:
proposal}` when no prompt is shown:
`{fingerprint, basis: human|ruleAllow|sessionGrant|tierDefault|ownJob, ruleId?,
grantId?, tier, sessionSequence, ruleRevision}`. `sessionSequence` and
`ruleRevision` are the positions at the moment of the proposal.

**Execution outcome** (the first matching row applies):

| Condition at the execution check | Result |
| --- | --- |
| Cancelled | `cancelled` |
| Resource resolution now fails | `rejected` with its reason |
| The new verdict is `deny` | `{status: denied, reason: stale, cause: denyRuleAdded \| blocklisted}` if the proposal verdict was not `deny` |
| The fingerprint differs from the binding | `{status: denied, reason: stale, cause: fingerprintChanged}` |
| A `tierChanged` to a stricter tier was recorded after `sessionSequence` | `{status: denied, reason: stale, cause: tierTightened}`. This applies to every basis, including human approvals |
| The basis was `ruleAllow` and that rule now has a `ruleRevoked` | `stale`, `cause: ruleRevoked` |
| The basis was `sessionGrant` and that grant now has a `grantRevoked` | `stale`, `cause: grantRevoked` |
| The new verdict is `allow` | Proceed |
| The new verdict is `ask` and the basis is `human` | Proceed. The approval stays valid, because nothing in the rows above happened |
| The new verdict is `ask` and the basis is not `human` | `stale`, with the most specific cause found, otherwise `policyChanged` |

Stricter tier order: `yolo` > `semi_auto` > `safe`, and moving left to right is
tightening. Loosening never upgrades a pending `ask` to an approval (X10).

Revocations that become durable **after** the execution-check line do not
affect that call (X9). This is the same rule as milestone 1: a started effect
is never interrupted by policy. Only cancellation interrupts `exec` effects
(section 6.4).

The model receives stale denials as `{status: denied, reason: stale, cause}`.
Human denials remain `{status: denied}`, byte for byte as in milestone 2.

## 3. Durable records

### 3.1 New session event types

All events keep `schemaVersion: 1` and the milestone 2 envelope (`sessionId`,
`runId`, `sequence`). New types and fields are additive, and readers ignore
unknown ones. New event types carry `at` (UTC ISO-8601 with milliseconds) for
the audit log. Existing types gain no timestamp.

| Type | When | Key fields |
| --- | --- | --- |
| `tierChanged` | `tier --set` consumed by the holder during a turn | `from`, `to`, `requestId` |
| `configSnapshot` | Right after `runStarted`, once per turn | Section 7 |
| `policyEvaluated` | Proposal phase, after `toolProposed`. Execution phase, right before `toolStarted` | `toolCallId`, `phase`, `verdict`, `deciding{code, ruleId?, grantId?, detail}`, `reasons[]`, `matches[]`, `offers[]`, `offeredScope?`, `binding?`, `stale?{cause}`, `ruleRevision`, `fingerprint` |
| `effectPreviewed` | A `write` call allowed without a prompt, before the execution check | `toolCallId`, `diff`, `proposedVersion` |
| `grantRecorded` / `grantRevoked` | A session grant is created or revoked | `grantId`, `role`, `tool`, `toolMajor`, `scope`, `requestId` |
| `jobSpawned` | After the process starts | `toolCallId`, `jobId`, `pid`, `processGroup?`, `cleanupMethod`, `identity` (section 6.6), `background` |
| `jobProgress` | At most once per second per job, after 2 s | `jobId`, `elapsedMs`, `stdoutBytes`, `stderrBytes`, `lastLine` |
| `jobFinished` | After exit and cleanup | `jobId`, `status: exited\|timedOut\|cancelled\|turnEnded`, `exitCode?`, `signal?`, `durationMs`, `cleanup{method, signals[], remaining: <int>\|unknown}`, `droppedBytes` |
| `jobReconciled` | `resolve` on an orphaned background job | `jobId`, `processAlive`, `terminated`, `cleanup?`, `requestId` |

Additive fields on existing types:

- `toolProposed`: `tool: {name, version, sideEffect}`.
- `approvalRequested`: `principal`, `tier`, `offers`, `offeredScope`,
  `binding`, and `command` (a display object for `exec`).
- `approvalDecided`: `grant`, `ruleId?`, `grantId?`.
- `toolStarted`: `sideEffect`. For `write`: `expectedVersion` and
  `proposedVersion`. For `exec`: `isolation: none`.

Session grants live in the session log. The `Transcript` fold derives the
active set: `grantRecorded` minus `grantRevoked`.

### 3.2 Rule store layout

```
<policyHome>/
  workspaces/
    <sha256(canonical workspace root)>/
      workspace.json      # {"schemaVersion":1,"workspace":"<canonical root>"}, written once
      rules.jsonl         # append-only, gapless sequence from 1
      rules.lock          # empty, used only for the OS lock
```

```json
{"schemaVersion":1,"sequence":1,"type":"ruleAdded","at":"2026-12-05T10:00:00.000Z","ruleId":"<32 hex>","requestId":"<id>","workspace":"/abs/W","effect":"allow","role":"coding","tool":"run_command","toolMajor":1,"scope":{"kind":"command","executable":"dart","resolved":"/opt/dart/bin/dart","argsPrefix":["check.dart"],"cwd":"."},"source":"prompt","sessionId":"<id>","toolCallId":"<id>"}
{"schemaVersion":1,"sequence":2,"type":"ruleRevoked","at":"2026-12-05T10:05:00.000Z","ruleId":"<32 hex>","requestId":"rv1","source":"cli"}
```

- **Revision** is the last committed `sequence`. Readers read without locking,
  stop at the last newline, and validate gapless sequences.
- **Writers** (`rules add` or `revoke`, a prompt answer of `a`) take the same
  lock as `SessionWriter`: an in-process `Set` plus
  `lockSync(FileLock.exclusive)` on `rules.lock`, 5 retries at 50 ms. Under the
  lock they repair a partial tail, check the `requestId` and identical-scope
  dedup, then append and flush.
- **Corruption** (a sequence gap, a JSON error before the last newline, or a
  `workspace.json` mismatch) fails closed: `send` exits 1 with
  `Corrupt rule store at sequence N` before `runStarted`, because deny rules
  could not be honored. `rules list` exits 1 too.
- The policy home must be outside the workspace. It is checked like the
  milestone 2 store. `SessionStore.list()` ignores `policy/`, because it has no
  `events.jsonl`.

### 3.3 Transcript and recovery changes

`Transcript.fold` keeps the milestone 2 `calls` map restricted to the milestone
2 call types: `toolProposed`, `approvalRequested`, `approvalDecided`,
`toolStarted`, `toolFinished` and `toolReconciled`. New types are folded into
**separate** maps: `policy[toolCallId]`, `jobs[jobId]`, `grants[grantId]` and
`tiers[runId]`. If `policyEvaluated` or `jobProgress` were folded into
`calls`, they would hide a trailing `toolStarted` and break unresolved
detection.

- `isEffect(event)`: true when `event['sideEffect']` is `write` or `exec`. For
  legacy events without the field, it is true when the name is `write_file` or
  `edit_file`. It replaces `isWrite` in the `unresolved` getter and in the
  crash hook. `isWrite` stays exported for compatibility.
- `unresolved` covers (a) calls whose last `calls` record is `toolStarted` and
  that are effects, and (b) background jobs with `jobSpawned` but neither
  `jobFinished` nor `jobReconciled`, in a turn that is not active.

Recovery table additions (section 2 of milestone 2 is otherwise unchanged):

| Last durable record | Derived state | `show` | Next `send` | `resolve` |
| --- | --- | --- | --- | --- |
| `policyEvaluated{phase: execution}` without `toolStarted` | `approvedNotStarted` (unchanged) | `Approved, not started` | Appends `toolFinished{interrupted, recovered}` | Not needed |
| `toolStarted{sideEffect: exec}` without `jobSpawned` | `unknown` (the spawn may have happened) | `Unresolved command: <exe> <args> (no pid recorded)` | Exit 5 | `toolReconciled{status: unknown, reconciliation: commandUnknown, processAlive: unknown}` |
| `jobSpawned`, foreground, without `toolFinished` | `unknown` | `Unresolved command: ... (pid N, alive\|exited\|unverifiable)` | Exit 5 | As J13. `--terminate` on POSIX only |
| `toolFinished{status: running}`, background job without `jobFinished` | `orphanedJob` | `Orphaned job <jobId> (pid N, ...)` | Exit 5 | `jobReconciled`, optionally `--terminate` |
| `toolStarted{sideEffect: write}` from a targeted edit | `unknown` | Versions come from `toolStarted.expectedVersion` and `proposedVersion` | Exit 5 | Milestone 2 outcome rules, using the recorded `proposedVersion` |

`DurableSession.observation` prefers `toolStarted.proposedVersion` when it is
present, and falls back to hashing `arguments.content` for legacy logs.

### 3.4 Model history

`Transcript.modelHistory` is unchanged in shape. The new event types are
excluded, like approvals. Command results enter the history through their
`toolFinished.result`, which is already truncated to 16 KiB per stream. Background
job completions reach the model only through `job_status` results.

### 3.5 Durability boundaries (additions)

| Boundary | Before it is durable | After it is durable |
| --- | --- | --- |
| `ruleAdded` | No rule. The prompt answer is not yet applied | The rule applies to every later proposal and execution check in every session on that workspace |
| `ruleRevoked` | The rule still allows | Every later execution check sees the revocation (X2). Calls that already passed theirs are unaffected (X9) |
| `policyEvaluated{phase: execution}` | Revocation, tightening and cancellation still stop the call | The call proceeds to `validate` and `toolStarted` |
| `toolStarted{exec}` | Nothing was spawned | A process may exist. Only `toolFinished`, `toolReconciled` or `jobReconciled` closes it |
| `jobSpawned` | No pid is known | The pid, group and identity are known, so `resolve --terminate` is possible |
| `jobFinished` | Cleanup is not confirmed | The group was signalled and verified empty (`remaining: 0`), or `remaining` reports otherwise |

Crash hook points (`HARNESS_TEST_EXIT_AFTER`) add `jobSpawned` and
`policyEvaluated`, where the latter means the execution phase. The existing
points are unchanged.

## 4. Dart interfaces

The signatures are normative. Parameter names may change in review, but the
behavior may not. Every library without `dart:io` stays free of it.

### 4.1 `lib/runtime.dart` (additive, no `dart:io`)

```dart
enum SideEffect { read, write, exec }
enum ToolVisibility { model, host } // host: registered, never sent to the model

class ToolMeta {
  final String name, version; // version is semver "MAJOR.MINOR.PATCH"
  final SideEffect sideEffect;
  final bool idempotent;
  final ToolVisibility visibility;
  final String resourceKind; // 'path' | 'command' | 'job' | 'none'
  const ToolMeta(this.name, this.version, this.sideEffect,
      {this.idempotent = false,
      this.visibility = ToolVisibility.model,
      this.resourceKind = 'none'});
  int get major;
  Json toJson(); // {name, version, sideEffect, idempotent, visibility, resourceKind}
}

class Principal {
  final String kind, role; // kind is always 'agent' in this milestone
  const Principal.agent(this.role) : kind = 'agent';
  Json toJson();
}

/// Resolved, normalized resource. Construction validates; escapes throw ArgumentError.
sealed class ResourceScope { Json toJson(); }
final class PathResource extends ResourceScope {
  final String path; // workspace-relative, '/' separators
  final bool exists;
}
final class CommandResource extends ResourceScope {
  final String executable; // as requested (bare name or workspace-relative)
  final String resolved; // absolute path after resolution
  final bool inWorkspace;
  final String? executableSha256; // set when inWorkspace
  final bool batch; // Windows .bat/.cmd
  final List<String> args;
  final String cwd; // workspace-relative
  final Map<String, String> env; // overrides only
}
final class JobResource extends ResourceScope { final String jobId; final bool owned; }
final class NoResource extends ResourceScope {}

class ToolContext {
  final String sessionId, runId, toolCallId;
  final Principal principal;
  final Cancellation cancellation;
  /// Appends a durable, sequenced event (jobSpawned, jobProgress, jobFinished).
  final void Function(String type, Json data) emit;
}

class Tool {
  final Json Function(Json) execute; // unchanged
  final Json schema;
  final String Function(Json)? diff;
  final void Function(Json)? validate;
  // New, all optional:
  final ToolMeta? meta;
  final ResourceScope Function(Json)? resource;
  final String Function(Json)? proposedVersion; // write tools
  final Future<Json> Function(Json, ToolContext)? start; // async and cancellable
  Tool(this.execute, {this.schema = const {}, this.diff, this.validate,
      this.meta, this.resource, this.proposedVersion, this.start});
  Tool.async(Future<Json> Function(Json, ToolContext) start, {/* same named */});
  /// Legacy derivation when meta == null: version '0.0.0',
  /// sideEffect = diff != null ? write : read, idempotent = diff == null.
  ToolMeta metaFor(String name);
}

enum ApprovalAnswer { deny, once, session, workspace, cancel }

abstract interface class PolicyGate {
  /// Emits nothing itself; Run records the returned decision.
  PolicyDecision proposal(ProposedCall call);
  /// Persists a session grant or workspace rule before approvalDecided.
  /// Returns {grantId} or {ruleId}, or null for once or deny.
  Future<Json?> persist(ProposedCall call, PolicyDecision decision, ApprovalAnswer answer);
  /// Polls controls, reloads rules, re-resolves and evaluates (section 2.6).
  Future<PolicyDecision> execution(ProposedCall call, Json binding);
  /// The redacted effective configuration (section 7); null means no snapshot event.
  Json? snapshot();
  bool get recordsEvents; // false for LegacyPolicyGate
}

class ProposedCall {
  final String toolCallId;
  final ToolMeta meta;
  final Json arguments;
  final ResourceScope? resource; // null if resolution threw (then rejected)
  final Principal principal;
}

/// Milestone 2 behavior: diff tools ask, every other tool is allowed, no new events.
class LegacyPolicyGate implements PolicyGate { /* ... */ }
```

`Run` gains optional parameters. Every existing argument keeps its meaning:

```dart
Run({
  // ...existing parameters...
  PolicyGate? policy, // default: LegacyPolicyGate()
  Principal principal = const Principal.agent('coding'),
  Future<ApprovalAnswer> Function(Json request)? decide, // preferred over approve
  Future<void> Function(String runId, String status)? beforeFinish, // job shutdown
});
```

The normative per-call loop in `Run.execute` replaces the milestone 2 body of
`for (final call in calls)`:

1. `toolProposed` (plus `tool`). An unknown tool, or a tool with `visibility:
   host`, gives `unavailable`, as before.
2. Resolve `resource`. If it throws `ArgumentError`, set the result to
   `{status: rejected, reason}`. If `policy.recordsEvents`, record
   `policyEvaluated{verdict: deny}` first.
3. `decision = policy.proposal(call)`. If `recordsEvents`, record
   `policyEvaluated{phase: proposal}`.
4. `deny` gives `{status: denied, reason: policy, code, ruleId?}`. If the
   resolution failed, the result is `rejected` instead.
5. For a `write` tool, compute `diff` (this runs `validate`, so `Conflict` gives
   `conflict` before any prompt, as before). If the verdict is `ask`, record
   `approvalRequested{diff, ...}`. If the verdict is `allow` and
   `recordsEvents`, record `effectPreviewed`.
6. For an `exec` tool with verdict `ask`, record `approvalRequested{command,
   ...}`.
7. Await `decide` or `approve` against `cancellation.signal`, as in milestone
   2. Then `persist`. Then `approvalDecided`.
8. `policy.execution(call, binding)`. A `stale` result or `deny` gives
   `denied`. When `recordsEvents`, record `policyEvaluated{phase: execution}`.
9. `validate`, `beforeEffect`, `toolStarted`, then `start(args, ctx)` or
   `execute(args)`, `afterEffect` and `toolFinished`.

After the model loop ends, `beforeFinish(runId, status)` runs before
`runFinished`. It stops and records background jobs.

### 4.2 `lib/policy.dart` (new, pure, no `dart:io`)

```dart
enum Tier { safe, semiAuto, yolo } // wire: 'safe', 'semi_auto', 'yolo'
Tier parseTier(String wire); // FormatException: 'Choose --tier safe, semi_auto or yolo'
enum Verdict { allow, ask, deny }
enum GrantScope { once, session, workspace }

sealed class RuleScope { Json toJson(); static RuleScope fromJson(Json j); }
final class AnyScope extends RuleScope {}
final class PathRuleScope extends RuleScope { final String path; final bool prefix; }
final class CommandRuleScope extends RuleScope {
  final String executable, resolved, cwd;
  final List<String> argsPrefix;
}

class Rule {
  final String ruleId, workspace, effect; // effect: 'allow' | 'deny'
  final String? role, tool; // null only for deny rules
  final int? toolMajor;
  final RuleScope scope;
  final int sequence;
  final Json provenance; // source, sessionId, toolCallId, requestId, at
}
class SessionGrant {
  final String grantId, role, tool;
  final int toolMajor;
  final RuleScope scope;
}
class RuleSet {
  final String workspace;
  final int revision;
  final List<Rule> active;
  final Set<String> revoked;
}

class Unscopable { final String reason; }

class PolicyConfig {
  final Tier tier;
  final Set<String> blocklist; // basenames
  final bool caseInsensitiveDeny; // true on macOS and Windows
  final bool persistentRulesAvailable; // false without a policy home
}

class PolicyQuery {
  final String workspace;
  final Principal principal;
  final ToolMeta tool;
  final ResourceScope? resource; // null means resolution failed
  final String? resolutionError; // reason code when resource == null
  final Json arguments;
  final PolicyConfig config;
  final RuleSet rules;
  final List<SessionGrant> grants;
}

class Reason { final String code, detail; final String? ruleId, grantId; Json toJson(); }
class RuleMatch { final String id, kind, effect; final String? overriddenBy; final bool hypothetical; }

class PolicyDecision {
  final Verdict verdict;
  final Reason deciding;
  final List<Reason> reasons;
  final List<RuleMatch> matches;
  final List<GrantScope> offers; // [] for deny/allow; [once] or [once, session, workspace?]
  final RuleScope? offeredScope;
  final Unscopable? unscopable;
  final String fingerprint;
  final int ruleRevision;
  final String nonInteractive; // 'allow' | 'denied' | 'rejected'
  final Json? stale; // {cause} at the execution phase only
  Json toJson();
}

class PolicyEngine {
  const PolicyEngine();
  PolicyDecision evaluate(PolicyQuery query);
  Object offeredScope(ToolMeta tool, ResourceScope resource); // RuleScope or Unscopable
  String fingerprint(String workspace, Principal p, ToolMeta t, ResourceScope r, Json args);
  /// Section 2.6 table. `since` holds session events after binding.sessionSequence
  /// and rule records after binding.ruleRevision.
  Json? staleness(Json binding, PolicyDecision now, List<Json> since);
  /// Validates a draft for `rules add` (allow: scopable; deny: no escape).
  Rule validateDraft(Json draft, {required String workspace, required bool caseInsensitive});
}
```

### 4.3 `lib/rules.dart` (new, `dart:io`)

```dart
class RuleStore {
  RuleStore(Directory policyHome);
  static String workspaceKey(String canonicalRoot); // sha256 hex
  /// Lock-free and fails closed. Throws FormatException('Corrupt rule store at sequence N').
  RuleSet load(String workspace);
  List<Json> records(String workspace); // all committed records, for `rules list --all`
  Future<RuleChange> add(String workspace, Rule draft, {required String requestId});
  Future<RuleChange> revoke(String workspace, String ruleId, {required String requestId});
}
class RuleChange { final Json record; final bool duplicate; }
class RuleStoreBusy implements Exception {} // exit 6, like SessionBusy
```

### 4.4 `lib/command.dart` (new, `dart:io`)

```dart
class OsIsolation {
  final bool available; // always false in this milestone
  final String mechanism; // 'none'
  final String warning; // section 7.3, exact text
}

class HostCapabilities {
  final String platform; // 'linux' | 'macos' | 'windows'
  final OsIsolation isolation;
  final String cleanupMethod; // 'processGroup' | 'descendantWalk' | 'taskkillTree'
  final bool processIdentity; // can verify an orphan before --terminate
  final bool caseInsensitivePaths;
  final List<String> signals; // cancel sources: ['SIGINT', 'SIGTERM', 'control'] or ['control']
  static HostCapabilities detect();
  Json toJson();
}

class CommandLimits {
  final Duration defaultTimeout; // 10 min
  final Duration maxTimeout; // 60 min
  final int resultTailBytes; // 16384 per stream
  final int spoolCapBytes; // 8 MiB per stream
  final Duration killGrace; // 2 s (POSIX TERM -> KILL)
  final Duration progressInterval; // 1 s
  final Duration progressDelay; // 2 s
}

class CommandEnvironment {
  /// The child env is ALLOWLIST(parent) + passEnv names + validated call overrides.
  final List<String> passEnv;
  static const blockedOverrides = ['PATH', 'PATHEXT', 'COMSPEC', 'SHELL']; // plus LD_*, DYLD_*
  Map<String, String> build(Map<String, String> parent, Map<String, String> overrides);
  List<String> names(); // for the snapshot; never values
}

abstract interface class ProcessLauncher {
  Future<LaunchedJob> launch(CommandResource r, Map<String, String> env, Directory spool);
}
class PosixGroupLauncher implements ProcessLauncher {} // section 6.3
class WindowsTreeLauncher implements ProcessLauncher {} // section 6.3

class LaunchedJob {
  final int pid;
  final int? processGroup;
  final String cleanupMethod;
  final Json identity;
  Stream<List<int>> get stdout, stderr;
  Future<int?> get exitCode; // null if killed before a status was recorded
  Future<Json> terminate(String reason); // returns the cleanup report
}

class CommandTools {
  CommandTools(Workspace workspace,
      {required Directory spool,
      required CommandEnvironment environment,
      CommandLimits limits = const CommandLimits(),
      ProcessLauncher? launcher,
      Set<String> blocklist = defaultBlocklist});
  Map<String, Tool> tools(); // run_command, job_status, job_cancel
  CommandResource resolve(Json args); // section 6.1; throws ArgumentError(code)
  Future<void> shutdown(String runId, void Function(String, Json) emit); // turnEnded
}
```

### 4.5 `lib/workspace.dart` (additive)

- `Workspace.tools({bool writable = false})` keeps its keys and adds `meta`,
  `resource` and `proposedVersion` to each tool. The schemas move from
  `fields()` to the explicit schemas of section 5. `fields()` stays exported.
- `Workspace.readRange(path, start, end)`, `Workspace.page(...)` and
  `Workspace.targetedEdit(...)` are internal helpers covered by unit tests.
- `Workspace.isWithin(String relative)` and
  `Workspace.caseInsensitive` (detected from the platform: macOS and Windows
  are `true`) are used by policy deny matching.

### 4.6 `lib/policy_host.dart` (new, `dart:io`)

```dart
class HarnessPolicy implements PolicyGate {
  HarnessPolicy({
    required DurableSession session,
    required SessionWriter writer,
    required Workspace workspace,
    required Tier tier,
    required Principal principal,
    RuleStore? rules, // null means no policy home
    required Map<String, Tool> tools,
    required HostCapabilities host,
    required CommandEnvironment environment,
    Set<String> blocklist = defaultBlocklist,
    required Json modelInfo, // {mode, provider, model, endpointOrigin}
    required String decisionSource, // 'prompt' | 'approve' | 'deny'
  });
}

/// The pure simulator used by `policy simulate`, `rules add --dry-run` and tests.
PolicyDecision simulate({
  required String workspace,
  required RuleSet rules,
  List<SessionGrant> grants = const [],
  List<Rule> hypothetical = const [],
  required Tier tier,
  required Principal principal,
  required String tool,
  required Json arguments,
  required HostCapabilities host,
});
```

### 4.7 `lib/durable.dart` (additive)

`DurableSession.submit` gains a named `PolicyOptions? policy` argument. It
holds `tier`, `role`, `policyHome`, `passEnv`, `blocklist` and `decide`. When
it is null, the milestone 2 behavior is unchanged. The CLI always passes it.
`submit` creates `HarnessPolicy` and `CommandTools` after acquiring the writer,
and passes `beforeFinish: commandTools.shutdown`. `_code` adds the mapping:
any `denied` result (human, policy or stale) gives 2. `ok` with any `exitCode`,
`timedOut` and `running` give 0.
The control-directory poller also consumes `tier-*` and `revoke-*` files.
`reconcile(callId, request, {bool terminate = false})` covers commands and
jobs.

## 5. File tool contracts

All schemas carry a top-level `description` string, which the OpenAI adapter
passes through unchanged inside `parameters`. Results keep their existing keys
in their existing order. New keys are appended after them, because tests and
the scripted `report` print maps.

| Tool | Version | Class | Idempotent | Schema (properties; required) | Result |
| --- | --- | --- | --- | --- | --- |
| `list_dir` | 1.1.0 | read | yes | `path: string`, `cursor: string`, `limit: integer 1..1000` (default 500); none required | `{entries: [string], total, hasMore, nextCursor?}` |
| `search_text` | 1.1.0 | read | yes | `query: string`, `path: string` (directory or file), `cursor`, `limit: 1..1000` (default 200); `query` required | `{searched: [path], matches: [{path, line, text, truncated?}], total, hasMore, nextCursor?, skipped: [path]}` |
| `read_file` | 1.1.0 | read | yes | `path`, `startLine: integer >= 1`, `endLine: integer >= 1`; `path` required | Whole: `{path, content, version}`. Ranged: `{path, content, version, startLine, endLine, totalLines, hasMore}` |
| `write_file` | 1.1.0 | write | no | `path`, `content`, `expectedVersion`; `path` and `content` required | `{status: ok, version}` |
| `edit_file` | 1.1.0 | write | no | `path`, `expectedVersion`, `content`, `oldText`, `newText`, `replaceAll: boolean`; `path` and `expectedVersion` required. The tool checks that exactly one of `content` or the pair `oldText`/`newText` is present | `{status: ok, version, replacements?}` |

Rules:

- **Cursors** are `base64url(json([tool, sha256(path + "\0" + query), lastKey]))`.
  `lastKey` is the last returned path, or `[path, line]` for `search_text`.
  Pages use keyset pagination, so the next page holds keys strictly greater
  than `lastKey`. A cursor that does not decode, or whose tool or hash does not
  match, is `invalidCursor`.
- **Lines** are split on `\n`. A trailing `\n` does not start a new line, so
  `""` has 0 lines and `"a\n"` has 1. A ranged `content` is the exact substring
  from the first byte of `startLine` through the terminating `\n` of `endLine`,
  if there is one. `\r` is preserved.
- **Whole-file read cap**: 4 MiB. Above it, a read without a range is rejected
  with `fileTooLarge`. Earlier milestones had no cap, and this is the only
  behavior change for read-only tools.
- **Targeted edit**: count non-overlapping occurrences of `oldText` in the
  decoded UTF-8 content. 0 gives `noMatch`. More than 1 without `replaceAll`
  gives `ambiguousMatch` with `count`. Otherwise replace. `expectedVersion` is
  checked first: a mismatch gives `conflict`, and so does a missing file.
  Matching is literal. `\n` in `oldText` does not match `\r\n`.
- **Diffs**: legacy `content` edits and `write_file` keep the milestone 2
  whole-file diff. Targeted edits use a unified diff with 3 lines of context
  and `\ No newline at end of file` markers.
- **Proposed version**: `proposedVersion(args)` returns the SHA-256 of the
  bytes the effect would write. It is computed during `diff` and recorded in
  `toolStarted`.

## 6. `run_command` and the job lifecycle

### 6.1 Contract

| Tool | Version | Class | Schema | Result |
| --- | --- | --- | --- | --- |
| `run_command` | 1.0.0 | exec | `executable: string` (required), `args: [string]`, `cwd: string` (workspace-relative, default `.`), `env: {string: string}`, `timeoutMs: integer 1000..3600000` (default 600000), `background: boolean` | Foreground: `{status: ok\|timedOut\|cancelled, exitCode?, signal?, stdout, stderr, stdoutBytes, stderrBytes, stdoutTruncated, stderrTruncated, notice?, durationMs, jobId}`. Background: `{status: running, jobId}` |
| `job_status` | 1.0.0 | read | `jobId` (required), `waitMs: 0..60000`, `stream: stdout\|stderr`, `offset: integer >= 0`, `limit: 1..65536` | `{jobId, status: running\|exited\|timedOut\|cancelled\|turnEnded, exitCode?, stdoutBytes, stderrBytes, data?, offset?, nextOffset?, eof?}` |
| `job_cancel` | 1.0.0 | exec (`ownJob` exemption) | `jobId` (required) | `{status: ok, job: {status, exitCode?, cleanup}}` |

Resolution and validation (`CommandTools.resolve`) run before policy. Each
failure throws an `ArgumentError` whose message is the reason code. Nothing is
spawned.

1. **`executable`** must be a bare name, with no `/`, `\` or `:`, resolved by
   the harness against **its own** `PATH` (and `PATHEXT` on Windows); or a
   workspace-relative path through `Workspace.resolve`, which must be an
   existing regular file. An absolute path gives `invalidExecutable`. A missing
   executable gives `executableNotFound`. If a bare name resolves inside the
   workspace (for example because `PATH` contains `.`), it is treated as a
   workspace executable.
2. **`cwd`** goes through `Workspace.resolve` and must be a directory, or it
   is `outsideWorkspace`.
3. **`args`**: no NUL characters (`invalidArguments`). The heuristic check
   `argumentEscapesWorkspace` rejects an argument, or the value after the first
   `=` of a `--flag=value` argument, that is absolute (`/x`, `~`, `C:\`, `C:/`,
   `\\server`), or relative with `..` segments that climb above the workspace
   root when resolved from `cwd`. This check is a named heuristic. It is not
   isolation, and the snapshot lists it under `guards`.
4. **`env`**: keys must match `^[A-Za-z_][A-Za-z0-9_]*$`. `PATH`, `PATHEXT`,
   `COMSPEC`, `SHELL`, `LD_*` and `DYLD_*` give `blockedEnv`. Values contain no
   NUL.
5. **Windows batch files**: see J14.

### 6.2 Environment

The child environment is built constructively:

- The platform allowlist from the parent: `PATH`, `HOME`, `USER`, `LOGNAME`,
  `LANG`, `LC_*`, `TERM`, `TZ`, `TMPDIR`, `TMP`, `TEMP`, `PUB_CACHE`,
  `DART_HOME`, `FLUTTER_ROOT`, `JAVA_HOME`, `ANDROID_HOME`, `ANDROID_SDK_ROOT`,
  `XDG_*`. On Windows also `SYSTEMROOT`, `WINDIR`, `COMSPEC`, `PATHEXT`,
  `USERPROFILE`, `APPDATA`, `LOCALAPPDATA`, `PROGRAMDATA`, `PROGRAMFILES`,
  `PROGRAMFILES(X86)`, `SYSTEMDRIVE`, `NUMBER_OF_PROCESSORS`,
  `PROCESSOR_ARCHITECTURE`.
- Plus the names given with `--pass-env A,B`.
- Plus validated call overrides.

`OPENAI_*` and every other variable are excluded unless they are named. The
snapshot lists names only, never values. Stdin is closed immediately after the
spawn.

### 6.3 Launch and process tree cleanup

**POSIX (Linux and macOS): `PosixGroupLauncher`.**

1. Spawn `/bin/sh` with `ProcessStartMode.detachedWithStdio`. Dart starts
   detached processes in a new session, and therefore a new process group.
   The command is
   `/bin/sh -c 'st=$1; shift; "$@"; c=$?; printf %s "$c" > "$st.tmp" && mv "$st.tmp" "$st"' harness-job <spool>/<jobId>/status <resolved> <args...>`.
   Arguments are passed as positional parameters and are never interpolated
   into the script. Detached processes do not expose `exitCode`, so the wrapper
   writes it to `status`.
2. Read the pgid of the child: `/proc/<pid>/stat` field 5 on Linux, `ps -o
   pgid= -p <pid>` on macOS. If it equals the harness's own pgid, or if it
   cannot be read, use `cleanupMethod: descendantWalk`: enumerate descendants
   by ppid (`/proc` or `ps -A -o pid=,ppid=`), kill leaves first, and report it.
   Otherwise use `cleanupMethod: processGroup`. **Never signal a group equal to
   the harness's own group.**
3. Completion is detected when `status` appears (polled every 50 ms) and the
   wrapper pid is gone. After completion, any leftover member of the group is
   terminated with the same procedure as cancellation. So a command that leaves
   a daemon behind in its group does not leak it, and `jobFinished.cleanup`
   reports what was killed.
4. **Terminate** (cancel, timeout, turn end, or `job_cancel`): send `SIGTERM`
   to `-pgid`, wait up to `killGrace` (2 s) while polling `kill -0 -pgid`, then
   send `SIGKILL` to `-pgid`, and poll for up to 2 s more. `remaining` is the
   count of group members still alive (0 when `kill -0` fails with `ESRCH`).
   Use `Process.killPid(-pgid, signal)` if the SDK passes negative pids through
   (verified by a unit test). Otherwise use `/bin/kill -s TERM -- -<pgid>`.

**Windows: `WindowsTreeLauncher`.**

- `Process.start(resolved, args, mode: normal, runInShell: false,
  includeParentEnvironment: false)` provides the exit code natively.
- Terminate with `taskkill /PID <pid> /T /F`, which kills the tree by parent
  links. There is no grace period. `remaining` is computed by checking each pid
  known from `jobSpawned`, and is `unknown` for descendants the harness never
  saw. `cleanupMethod: taskkillTree`, which the matrix in section 9 reports as
  best effort.

**Escapes**, documented and reported, not hidden: a descendant that calls
`setsid` or daemonizes on POSIX, or a Windows grandchild whose parent already
exited, is not reached. Job Objects (Windows) and cgroups (Linux) are named
future work.

### 6.4 Lifecycle and cancellation

```
validate+resolve -> policy proposal -> [approval] -> execution check
  -> toolStarted{exec, isolation: none}            (durable before spawn)
  -> launch -> jobSpawned                           (durable)
  -> stream stdout/stderr to spool; jobProgress every >= 1 s after 2 s
  -> exit | timeout | cancellation | turn end
  -> terminate group (also after a normal exit, for leftovers) -> jobFinished
  -> toolFinished (foreground) | job remains for job_status (background)
```

- **Cancellation interrupts exec effects.** This is a deliberate exception to
  the milestone 1 rule, which still holds for `write`. The token signal
  triggers `terminate('cancelled')`. The result is `{status: cancelled,
  cleanup}`. The turn then ends `cancelled` (exit 3).
- SIGINT and, new, SIGTERM on POSIX cancel the token. On Windows the `cancel`
  command is the only source.
- **Turn end** (any terminal status): `beforeFinish` terminates every running
  background job with reason `turnEnded`, records `jobFinished`, and only then
  is `runFinished` appended. Jobs never outlive their turn in this milestone.
- **Timeout**: `timeoutMs` measured from the spawn. Its result is `timedOut`.

### 6.5 Output

- Each stream is written to `<session>/jobs/<jobId>/stdout` or `stderr` as raw
  bytes, up to `spoolCapBytes`. Bytes beyond the cap are counted in
  `droppedBytes`, and a ring buffer still keeps the true last 16 KiB.
- `stdout` and `stderr` in the result are the last `resultTailBytes`, decoded
  with `utf8.decode(allowMalformed: true)`. When the output is truncated,
  `notice` is
  `"stdout truncated to the last 16384 of N bytes; call job_status with jobId, stream and offset to read more"`.
  The notice is never spliced into the output text.
- `job_status` with `stream` reads spool bytes `[offset, offset + limit)` and
  decodes them leniently. A boundary may split a UTF-8 sequence. That is a
  documented limit, and `nextOffset` is a byte offset.
- The spool lives under the session directory, which is outside the workspace.
  The `--session` legacy mode uses `<session>/jobs` as well. Library hosts
  supply `spool:`.

### 6.6 Orphans after a harness crash

`jobSpawned.identity` holds the spool `status` path, which is unique per job.
On POSIX, `resolve` reads `/proc/<pid>/cmdline` (Linux) or `ps -o args= -p
<pid>` (macOS). The process is the same one only if that command line contains
the status path. Otherwise `processAlive` is `false`, because the pid may have
been reused. `--terminate` kills the group only after the identity matches.
Windows reports `processIdentity: false`, so `processAlive` is `unverifiable`
and `--terminate` is refused.

## 7. Effective configuration snapshot and audit

### 7.1 Snapshot

`configSnapshot` is appended right after `runStarted`. It is built
**constructively** from a fixed field list, never by scrubbing a larger
object:

```json
{
  "type": "configSnapshot", "snapshotVersion": 1, "at": "...",
  "principal": {"kind": "agent", "role": "coding"},
  "workspace": "/abs/W",
  "host": {"platform": "linux", "dartVersion": "3.14.2"},
  "policy": {
    "tier": "safe",
    "matrix": {"read": "allow", "write": "ask", "exec": "ask"},
    "decisionSource": "prompt",
    "blocklist": ["doas", "pkexec", "runas", "su", "sudo"],
    "blocklistNote": "Matches the direct executable only; not a boundary against shell indirection.",
    "ruleStore": {"available": true, "path": "/abs/S/policy/workspaces/<key>", "revision": 3, "activeRuleIds": ["..."]},
    "sessionGrantIds": ["..."],
    "denyCaseFolding": false
  },
  "tools": [{"name": "list_dir", "version": "1.1.0", "sideEffect": "read", "idempotent": true, "visibility": "model", "resourceKind": "path"}],
  "command": {
    "osIsolation": {"available": false, "mechanism": "none", "warning": "<section 7.3 text>"},
    "guards": ["workspacePathResolution", "symlinkRejection", "cwdContainment", "argumentPathHeuristic", "environmentAllowlist", "executableResolution", "blocklist"],
    "cleanupMethod": "processGroup",
    "processIdentity": true,
    "environmentNames": ["HOME", "LANG", "PATH", "TMPDIR"],
    "limits": {"defaultTimeoutMs": 600000, "maxTimeoutMs": 3600000, "resultTailBytes": 16384, "spoolCapBytes": 8388608}
  },
  "model": {"mode": "live", "provider": "openai", "model": "coding/auto", "endpointOrigin": "https://gateway.example"},
  "digest": "<sha256 of canonical JSON of every field above except at and digest>"
}
```

Never included: environment values, API keys, `Authorization` headers, URL
paths, queries or user info, or file contents. `$H config` prints the
snapshot. A test (J12) seeds a sentinel secret value and greps every
artifact for it.

### 7.2 What counts as the audit log

The audit log is the session's `events.jsonl` plus the workspace's
`rules.jsonl`. Both are append-only and gapless. Every call has a complete
chain: `toolProposed` → `policyEvaluated{proposal}` → optionally
`approvalRequested`, `approvalDecided` and `ruleAdded`/`grantRecorded` →
`policyEvaluated{execution}` → `toolStarted` → optionally `jobSpawned`,
`jobProgress` and `jobFinished` → `toolFinished`. A call that was paused has
`verdict: ask`.

### 7.3 Isolation warning

Exact text, with `<platform>` being `linux`, `macos` or `windows`:

```
Warning: OS-level isolation is unavailable on <platform>; run_command runs with only workspace and application-level guards.
```

- It is stored in `configSnapshot.command.osIsolation.warning` every turn.
- It is printed to stderr once per process, right before the first
  `run_command` reaches `toolStarted`.
- Each `run_command` `toolStarted` carries `isolation: none`.
- `capabilities` prints it.

No output, field or document describes the application-level guards as a
"sandbox" or as "isolation". A test asserts that the word `sandbox` does not
appear in the snapshot or in the CLI's stdout and stderr.

### 7.4 `policy explain` output

One JSON line per call:

```json
{"toolCallId": "...", "tool": "run_command@1.0.0", "sideEffect": "exec", "principal": {"kind": "agent", "role": "coding"},
 "tier": "safe", "resource": {"kind": "command", "executable": "dart", "args": ["check.dart"], "cwd": "."},
 "proposal": {"verdict": "ask", "deciding": {"code": "tierDefault", "detail": "safe: exec requires approval"}, "matches": []},
 "approval": {"offers": ["once", "session", "workspace"], "answer": "workspace", "ruleId": "..."},
 "execution": {"verdict": "allow", "basis": "human", "stale": null},
 "outcome": {"status": "ok", "exitCode": 1}, "isolation": "none",
 "sequences": [12, 13, 14, 15, 16, 17, 18, 19]}
```

`sequences` lists the event sequences it was derived from, so a reviewer can
check it against the raw log. Legacy calls without policy events print
`proposal: null` and `"legacy": true`.

## 8. CLI surface (`example/harness.dart`)

### 8.1 Parsing

The first argument is the action. `rules` and `policy` take a sub-action as
the second argument. Options may appear in any order after that, and tests
append `--store` last. New value options: `--tier`, `--role`, `--policy-home`,
`--pass-env`, `--block`, `--tool`, `--path`, `--command`, `--args` (a JSON
array), `--cwd`, `--effect`, `--rule`, `--grant`, `--arguments` (a JSON
object), `--with-rule` (a JSON object), `--turn`, `--set`. New flags:
`--prefix`, `--all`, `--dry-run`, `--non-interactive`, `--terminate`.

### 8.2 Commands

| Command | Behavior |
| --- | --- |
| `send ... [--tier T] [--role R] [--policy-home P] [--pass-env A,B] [--block a,b]` | As in milestone 2, under the policy. The defaults are `safe`, `coding` and `<store>/policy` |
| `tier --store S --id X --set T [--request-id r]` | Writes `control/tier-<turn>-<sha256(r)>.json` for the active turn, which records `tierChanged`. Prints `Tier change requested for turn <t>`. When idle, prints `No active turn` and exits 0 |
| `rules list (--store S \| --policy-home P) --workspace W [--all] [--id X]` | One JSON line per active rule, or per rule with `status` when `--all` is given. With `--id`, session grants follow with `scope: session` |
| `rules add (--store S \| --policy-home P) --workspace W --tool T [--role R] (--path p [--prefix] \| --command exe --args '[...]' [--cwd c]) [--effect allow\|deny] [--request-id r] [--dry-run]` | Validates (R5), dedups (R7), and appends `ruleAdded` with `source: cli`. Prints the record. `--role` defaults to `coding` for allow rules. Deny rules may omit `--role`, `--tool` and the scope |
| `rules revoke (--store S \| --policy-home P) --workspace W --rule <id> [--request-id r]` / `rules revoke --store S --id X --grant <id>` | Section 2.5 |
| `policy simulate --workspace W --tool T --arguments J [--tier T] [--role R] [--id X] [--with-rule J] [--non-interactive]` | Prints the `PolicyDecision.toJson()` line. Read-only, and it never resolves into a writer lock |
| `policy explain --store S --id X --call C` | Section 7.4 |
| `config --store S --id X [--turn T]` | Prints the `configSnapshot` of the last or named turn. With `--workspace` instead of `--id`, prints a preview snapshot for the given flags without writing |
| `capabilities` | Prints `HostCapabilities.toJson()` with the warning |
| `resolve --call C [--terminate]` | Section 3.3 and J13 |

### 8.3 Approval prompt

The diff or the command display comes first. It is followed by the block, and
the last line is the question. The question starts with `Approve this change?`
for `write` tools (milestone 2 compatible) and `Approve this command?` for
`exec`. Lines for scopes that are not offered are omitted. The bracket list
shows only the offered keys:

```
Approval required
  Principal: agent (role: coding)
  Tool: run_command@1 (exec)
  Resource: command dart ["check.dart"] in cwd .
  Tier: safe (exec requires approval)
  [y] once: this call only
  [s] session: allow run_command@1 for role coding: executable dart (/opt/dart/bin/dart), arguments starting with ["check.dart"], cwd . — until revoked in session <sessionId>
  [a] always in workspace /abs/W: allow run_command@1 for role coding: executable dart (/opt/dart/bin/dart), arguments starting with ["check.dart"], cwd . — saved to /abs/S/policy/workspaces/<key>/rules.jsonl; revoke with `rules revoke --rule <id>`
Approve this command? [y/N/s/a/cancel]
```

For a write the resource line is `Resource: file calc.dart`, and the saved
scope reads `path calc.dart (exact)`. Answers: `y`, `yes` or `approve` →
`once`. `s` or `session` → `session`. `a` or `always` → `workspace`. `cancel`
cancels. Anything else denies. An answer of `s` or `a` that was not offered
prints `Option not offered; denied.` and denies. `--decision approve` means
`once`, and `--decision deny` denies, as in milestone 2. They never create
grants or rules. Persistent rules from automation go through `rules add`, so
the scope is always explicit.

## 9. Cross-platform matrix

`capabilities` reports exactly this table for the running host. The CI matrix
(Linux, macOS and Windows) asserts the row for its platform.

| Capability | Linux | macOS | Windows |
| --- | --- | --- | --- |
| OS-level isolation | **None** (warn and run) | **None** (warn and run) | **None** (warn and run) |
| New process group per job | Yes (detached mode + `/bin/sh` wrapper) | Yes (same) | No |
| `cleanupMethod` | `processGroup`, falling back to `descendantWalk` | `processGroup`, falling back to `descendantWalk` | `taskkillTree` (best effort) |
| Graceful stop | `SIGTERM`, then `SIGKILL` after 2 s | Same | Forced (`/F`) |
| Exit code source | Wrapper `status` file | Same | `Process.exitCode` |
| Leftover processes after a normal exit | Group cleaned | Group cleaned | Not tracked |
| Daemonizing descendants (`setsid`) | Escape, documented | Escape, documented | Orphans of exited parents escape |
| pgid and identity source | `/proc` | `ps` | Unavailable |
| `resolve --terminate` | Yes | Yes | Refused |
| Cancel sources | SIGINT, SIGTERM, `cancel` | SIGINT, SIGTERM, `cancel` | `cancel` |
| Executable resolution | `PATH` | `PATH` | `PATH` + `PATHEXT`; `.bat`/`.cmd` are once-only with restricted arguments |
| Deny rule path matching | Case-sensitive | Case-folded | Case-folded |
| Allow rule path matching | Case-sensitive | Case-sensitive | Case-sensitive |
| Executable path comparison | Exact | Case-insensitive | Case-insensitive |
| Symlink tests | Run | Run | Skipped without developer privileges (as today) |

## 10. Edge cases and failure paths

| Area | Case | Required behavior |
| --- | --- | --- |
| Policy | The rule store is corrupt | `send` exits 1 before `runStarted` (fail closed). `rules list` exits 1 |
| Policy | The rule store is busy beyond the retries | A prompt answer of `a` records `{status: denied, reason: ruleStoreBusy}` and saves nothing. `rules add` exits 6 |
| Policy | A tool is not in the registry or is `host`-visible | `unavailable`, and no policy event (as before) |
| Policy | A legacy library tool has no meta | `metaFor` derivation. `LegacyPolicyGate` keeps the milestone 2 events |
| Policy | Arguments do not match the schema | `rejected{invalidArguments}` before approval |
| Policy | Two prompts in one model reply | Evaluated sequentially. An `a` answer on the first call applies to the second call's proposal |
| Policy | A tier tightening is recorded while no call is pending | Applies to later proposals. Already-finished calls are unaffected |
| Rules | A rule names a tool major the registry no longer has | Inert, and `rules list` marks it `inactiveReason: toolMajorMismatch` |
| Rules | A workspace is moved or renamed | The canonical path changes, so its rules no longer apply (fail closed). `rules list --workspace <old path>` still works if the path is supplied |
| Rules | `rules add` for a path that does not exist yet | Allowed. Rules are scopes, not file handles |
| Files | A non-UTF-8 file in `read_file` or an edit | `rejected{notUtf8}`. In search it goes to `skipped` |
| Files | A UTF-8 BOM | Preserved as content. Line 1 includes it |
| Files | `edit_file` on a directory | `rejected` |
| Files | An external change between the approval and the rename | Detected by the milestone 1 second `validate` before the rename. Concurrent writers outside the harness are not locked out (a named limit) |
| Command | The executable is replaced on disk after approval (outside the workspace) | Not detected, because only workspace executables are hashed. Named limit |
| Command | The command writes into the workspace | Allowed. Commands are effects. Later edits conflict through versions |
| Command | Output contains invalid UTF-8 | Lenient decode in results. The spool keeps the raw bytes |
| Command | A huge number of progress lines | Rate-limited to one event per second. `lastLine` is capped at 200 characters |
| Command | The spool disk is full | The job is terminated, `jobFinished{status: cancelled, reason: spoolWriteFailed}`, and the result is `rejected` |
| Command | The harness's own stdin is a closed pipe | Prompts deny on end of input (milestone 2). Children never inherit it |
| Command | `background: true` in a turn that ends `completed` | `turnEnded` cleanup before `runFinished` |
| Concurrency | Two sessions on one workspace run commands at once | Allowed. Each has its own writer lock and spool. Rules are shared and read lock-free |
| Concurrency | `rules revoke` while a session holds its writer lock | Works. Rule writes use a separate lock |
| Concurrency | A control file for an older turn | Deleted without effect (milestone 2 rule) |
| Recovery | A crash between `ruleAdded` and `approvalDecided` | The rule remains, with provenance. The call recovers as `approvalInterrupted`. The rule is not used for that call |
| Recovery | A crash during `terminate` | `jobFinished` is missing, so the call is `unknown` on reopen. `resolve --terminate` finishes the cleanup |

## 11. Scripted model grammar (`example/scripted_agent.dart`)

The existing forms (`find references to`, `replace X with Y` using whole-file
`content`, `report`, and the help answer containing `replace OLD with NEW`)
are byte-for-byte unchanged. New forms, matched in this order and anchored at
the start:

- `run <exe> [args...]`: the arguments are split on whitespace. The model
  calls `run_command {executable, args}`. The answer is
  `exit <code>: <last non-empty stdout line>` for `ok`, and the result status
  otherwise (`denied`, `timedOut`, `cancelled`, or `rejected: <reason>`).
- `start <exe> [args...]`: the model calls `run_command {..., background:
  true}`, then `job_status {jobId, waitMs: 1000}` repeatedly while the status
  is `running`. The answer is `job <status> exit <code>`.
- `fix <path> replacing <old> with <new> then run <exe> [args...]`:
  1. `run_command` for the check. If `exitCode` is 0, the answer is
     `Already passing`.
  2. `search_text {query: old, path}`. With no match, the answer is
     `No match for <old>`.
  3. `read_file {path, startLine: max(1, line - 2), endLine: line + 2}`.
  4. `edit_file {path, expectedVersion, oldText: old, newText: new}`. If the
     status is not `ok`, the answer is `Edit <status>`.
  5. `run_command` again. The answer is `Check passed (exit 0)` or
     `Check failed (exit <n>)`.
  Any non-`ok` command result answers with that status.

The help answer lists all six forms.

## 12. Tests and verification

### 12.1 Test files

| File | Covers |
| --- | --- |
| `test/phase3_acceptance_test.dart` | K1, the first failing test |
| `test/policy_engine_test.dart` | Pure: the T9 matrix, sections 2.1–2.3, R10–R13, the staleness table of section 2.6, fingerprints, deny case folding by flag |
| `test/rule_store_test.dart` | Layout, gapless sequences, tail repair, corruption fails closed, dedup, X12 using processes, R9 |
| `test/policy_cli_test.dart` | T1–T8, R1–R8, R14–R16 as processes |
| `test/policy_race_test.dart` | X1–X12 with `HARNESS_TEST_HOLD_BEFORE`. X13 at the library level |
| `test/file_tools_test.dart` | F1–F19 |
| `test/command_test.dart` | J1–J12 and J14. The process-tree fixture checks liveness per platform |
| `test/command_recovery_test.dart` | J13, F20, and the section 3.3 additions |
| `test/snapshot_test.dart` | The snapshot field list, the digest, the redaction sentinel, the isolation warning text, the `sandbox` wording check, and `capabilities` per platform |
| `test/run_policy_test.dart` | The library `Run` loop order (section 4.1), `LegacyPolicyGate` event identity (E6), `beforeFinish` |
| Existing files | Unmodified (E1, E2) |
| `test/phase3_live_test.dart` (tag `live`) | Section 12.3 |

### 12.2 Offline checklist (the release gate)

- [ ] `dart pub get --enforce-lockfile`. No new dependencies. FFI is not used.
- [ ] `dart format --output=none --set-exit-if-changed .`
- [ ] `dart analyze --fatal-infos`
- [ ] `dart test` on Linux, macOS and Windows in CI, with the `live` tag
      skipped when no key is present.
- [ ] K1 passes on all three platforms. K1.9 shows both pids dead everywhere,
      and `remaining: 0` on Linux and macOS.
- [ ] Every milestone 1 and 2 test file is unmodified (`git diff main --
      test/` shows additions only), and `example/demo.dart` is byte-identical.
- [ ] A milestone 2 session fixture continues with `send report` (E3).
- [ ] The secret sentinel never appears in any store, policy home or stdout
      artifact (J12).
- [ ] `rules.jsonl` and `events.jsonl` are gapless after the race tests.
- [ ] No orphaned fixture processes remain after the suite. A suite
      `tearDownAll` scans for the `slow_child.dart` command line on POSIX and
      fails if it finds any.
- [ ] The README has a "Coding agent and permissions" section with the
      commands of section 12.4, run verbatim in a temporary directory by
      `test/readme_commands_test.dart` (POSIX only).

### 12.3 Live acceptance (`coding/auto`)

Environment: `OPENAI_API_KEY` set. `OPENAI_BASE_URL` points at the
OpenAI-compatible gateway. `OPENAI_MODEL=coding/auto`. The test is tagged
`live` and skipped without the key. Timeout 10 minutes.

`test/phase3_live_test.dart`, with assertions tolerant of model variation:

1. **Fix a failing test in `semi_auto`**: the fixture workspace of section 1.0,
   `send --tier semi_auto --model live --provider openai --decision approve
   --message "The check 'dart check.dart' fails. Find and fix the bug in
   calc.dart with a targeted edit, then run the check again with run_command.
   Do not modify check.dart."`. Assert: exit 0. Running `dart check.dart` in
   the test afterwards exits 0, and `check.dart` is byte-identical. The log has
   at least one `run_command` `toolFinished` with `exitCode: 1` before an
   `edit_file` with `status: ok`, followed by a `run_command` with `exitCode:
   0`. Every `edit_file` used `oldText` or the version-checked `content`. No
   `conflict` and no `rejected` escape results. `configSnapshot.model.model`
   is `coding/auto`. `configSnapshot.command.osIsolation.available` is
   `false`.
2. **Safe tier with a persistent rule**: a fresh session in `safe` with
   `--decision prompt`. The test answers `a` to the first `run_command` prompt
   whose resource is `dart ["check.dart"]`, and `y` to any other prompt.
   Restart, and send "Run dart check.dart and report the exit code.". Assert:
   that command has no prompt and is decided by `ruleAllow`. Revoke the rule
   and send again with `--decision deny`. Assert: exit 2, or exit 0 with an
   answer that states the denial, and no `jobSpawned`.
3. **Long-running cancel**: `--tier yolo`, "Run dart slow.dart using
   run_command and wait for it." Once `pids.txt` exists, `cancel`. Assert: exit
   3 and both pids dead.
4. **Provider shape**: the request body contains `run_command` with its
   `parameters.description`, and every tool result message carries the
   truncated `stdout` field.

Manual checklist for the implementer, recorded in the pull request
description:

- [ ] Run section 12.4 verbatim with `--model live --provider openai` and
      `OPENAI_MODEL=coding/auto`, and paste `capabilities`, `rules list` and
      one `policy explain` output.
- [ ] Note the platform(s) on which the live run happened. CI covers only the
      offline gate on the other platforms.

### 12.4 Demo commands (POSIX, for the README)

```sh
d=$(mktemp -d); cp -R test/fixtures/phase3 "$d/work"
h() { dart run example/harness.dart "$@"; }
id=$(h new --store "$d/store" --workspace "$d/work")
turn() { h send --store "$d/store" --id "$id" "$@"; }

turn --message 'fix calc.dart replacing a - b with a + b then run dart check.dart'
#   answer "a" at the command prompt, "y" at the change prompt
turn --message 'run dart check.dart' </dev/null            # no prompt: rule hit
h rules list --store "$d/store" --workspace "$d/work"
h policy simulate --store "$d/store" --workspace "$d/work" --tool run_command \
  --arguments '{"executable":"dart","args":["check.dart"]}'
h rules revoke --store "$d/store" --workspace "$d/work" --rule "$ruleId"
turn --message 'run dart check.dart' --decision deny || test "$?" -eq 2
turn --tier semi_auto --message 'replace a + b with b + a' </dev/null
turn --tier yolo --message 'run dart slow.dart' &          # then, in another terminal:
h cancel --store "$d/store" --id "$id"                     # exit 3, process tree gone
h policy explain --store "$d/store" --id "$id" --call "$callId"
h config --store "$d/store" --id "$id"
h capabilities
```

## 13. Delivery order inside the single pull request

Each step is a commit that starts from a failing test. The K1 test is
committed first with `skip: 'phase 3 in progress'` removed only in the final
step. The intermediate steps keep CI green with their own tests.

1. K1 acceptance test and fixtures (skipped). `ToolMeta`, `Principal`,
   `LegacyPolicyGate`, and the loop reorder in `Run` with E6 identity tests.
2. `lib/policy.dart`: the pure engine, the matrix, matching, scopability and
   the staleness table.
3. `lib/rules.dart`: the rule store, locking, dedup and corruption handling.
4. `HarnessPolicy`, the `configSnapshot`, the prompt format, and the `rules`,
   `policy` and `config` commands (T1–T9, R1–R16).
5. Execution check, control files for `tier` and revocation, the hold hook
   (X1–X13).
6. File tool upgrades (F1–F20) and `proposedVersion` recovery.
7. `lib/command.dart`: resolution, environment, POSIX and Windows launchers,
   spool, progress and cleanup (J1–J12, J14).
8. Command recovery and `resolve --terminate` (J13), and the transcript
   `isEffect` change.
9. Scripted grammar, `capabilities`, README section, readme command test, and
   unskipping K1.
10. Live test (tag `live`).

## 14. Out of scope and named limits

- Any OS-level sandbox: seccomp, namespaces, `bwrap`, `sandbox-exec`,
  AppContainer, Job Objects or cgroups. These are reported as unavailable,
  never emulated.
- Network egress control for commands.
- Jobs that outlive their turn, or detached daemons.
- Answering approvals or adding rules from the model itself. The model has no
  tool that touches policy.
- Approvals answered from a second client (milestone 2 limit, kept).
- Unicode normalization of paths in rule matching.
- Detecting replacement of executables outside the workspace after approval.
- Locking out external writers between version check and rename (milestone 1
  limit, kept).
- Prompt truncation or summarization beyond the per-stream output tail.
- Rule expiry and time-based grants.
- A user-level default policy home (`--store` or `--policy-home` stays
  explicit, like the store in milestone 2).
- Flutter bindings.
