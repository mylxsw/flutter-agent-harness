# TUI CLI Design: the `harness` Terminal Coding Agent on `nocterm`

For current setup and credential behavior, see the [terminal agent guide](../packages/harness_cli/README.md). The design below records the earlier environment-variable workflow.

Status: this is a design document. None of it is implemented yet. It builds
on `main` at `47c5596`, which shipped the line REPL specified in
`docs/interactive-cli.md`. The work lands as one pull request, built
test-first in the order of section 13.

Scope: this document turns the line-oriented `harness` REPL into a
full-screen terminal coding agent. The product bar is Claude Code or Codex
CLI. The TUI runs on [`nocterm`](https://pub.dev/packages/nocterm) `^0.9.0`
and lives in a new sub-package, `packages/harness_cli/`, so the core library
stays free of terminal UI code.

The plain line REPL stays. It is the automatic fallback for pipes, scripts
and `--plain`, and it keeps the behavior that `docs/interactive-cli.md`
specifies. That document still governs plain-mode output, configuration,
`harness init`, profiles, providers and the scripted model. This document
changes only the package layout and adds the TUI front end.

## 0. Locked product decisions

These decisions come from the product owner. The implementation must not
change them, and review must reject any change that does.

1. **TUI framework.** The full-screen UI is built on `nocterm: ^0.9.0`. It
   uses `StatefulComponent`, `Column` and `Row`, `ListView`, `TextField`,
   `MarkdownText`, `Focusable`, and `testNocterm()` for headless tests. No
   code hand-writes screen layout, cursor addressing or raw input parsing
   that `nocterm` already provides.
2. **Package isolation.** The CLI moves into `packages/harness_cli/`, a
   separate Dart package in this repository. It depends on the root
   `flutter_agent_harness` package through a path dependency (section 2.1).
   The root package keeps exactly two runtime dependencies, `crypto` and
   `path`. It has no `nocterm`, no `ffi`, no `dart:ffi` and no terminal UI
   code, so Flutter mobile and desktop apps can depend on it cleanly.
   `packages/harness_cli` provides the `harness` executable
   (`bin/harness.dart`). It must support both
   `dart pub global activate --source path packages/harness_cli` and
   `dart compile exe packages/harness_cli/bin/harness.dart -o harness`.
3. **Product goal.** The demo-like line REPL becomes a polished, user-ready
   terminal coding agent that is comparable in usability to Claude Code and
   Codex CLI.
4. **Carried over from `docs/interactive-cli.md`, section 0:**
   - Every turn goes through `DurableSession.submit`.
   - Configuration lives at the user level, and profiles never contain
     secrets.
   - `harness init`, `harness config path`, `harness config show` and
     `harness providers` behave as they do today.
   - `Ctrl+C` during an active turn cancels the turn and keeps the session.
   - `example/demo.dart` and `example/harness.dart` stay byte-for-byte
     unchanged.
   - Every repository artifact is English.

## 1. Design rules

- **U1. One controller, two front ends.** A frontend-neutral
  `AgentController` owns sessions, the active profile, the tier, turn
  execution, slash command semantics and interaction requests (approval,
  question and pause). The plain REPL and the TUI are thin views over it. No
  policy, session or budget logic is duplicated in a view.
- **U2. The journal is the truth.** This carries over rule R1 from
  `interactive-cli.md`. The conversation viewport is a projection of
  journal events. On `--resume`, `/resume` or a session picked in
  `/sessions`, the viewport is rebuilt from `events.jsonl` by the same
  reducer that handles live events. Info cards (`/status`, `/config`,
  `/compact`) are view-only and are never journaled.
- **U3. One writer.** This carries over rule R2. Commands that write
  (`/compact now`, revoking a rule or grant, `/resolve`, `/new`, `/resume`,
  and resuming from `/sessions`) are rejected while a turn is active. The
  view shows a notice, and nothing is queued.
- **U4. Safe by default.** Every ambiguous answer at an approval prompt
  denies. This includes `Esc`, `Ctrl+C`, losing focus, leaving the app and
  end of input. An approval overlay ignores keystrokes for an arming
  interval after it opens, so a key the user was typing in the composer
  can never approve an effect (section 6.2).
- **U5. Untrusted text is data.** Model output, tool output, file content,
  diffs, journal text and config values are redacted for secrets and then
  stripped of terminal control characters before they reach any component.
  One function does this, `displayText()` (section 10.4).
- **U6. Keyboard first, mouse optional.** Every action has a key binding.
  The mouse wheel scrolls the viewport. A click is never the only way to do
  anything.
- **U7. Core is additive only.** This carries over rule R4. This design
  needs no core change (section 12).
- **U8. Dependency budget.** Only `packages/harness_cli/pubspec.yaml` gains
  dependencies: `nocterm`, plus `crypto` and `path`, which it already
  uses. The root
  `pubspec.yaml` and `pubspec.lock` do not change. The only exception is
  removing the root `executables` entry (section 2.3).
- **U9. Adapters stay removable.** This carries over rule R7. The CLI's
  provider registry keeps the `// adapter:<family>` markers, and the
  adapter isolation test covers the new location (section 2.4).

## 2. Package layout and migration

### 2.1 Path dependency, not a pub workspace

Use two independent packages. `packages/harness_cli` declares
`flutter_agent_harness: {path: ../..}` and commits its own
`pubspec.lock`.

The alternative is a Dart pub workspace, where the root lists
`workspace: [packages/harness_cli]` and the member declares
`resolution: workspace`. It is rejected for this repository for four
reasons:

- A workspace has a single lockfile and a single package config. That puts
  `nocterm`, `ffi`, `hotreloader`, `image`, `markdown` and `zmodem` into the
  root `pubspec.lock` and into the root's `.dart_tool/package_config.json`.
  An accidental `import 'package:nocterm/...'` in root `lib/` would then
  resolve and analyze cleanly, because the root has no lint that rejects it.
  Decision 2 would rely on a lint instead of on resolution.
- The adapter isolation test runs `dart pub get --offline --enforce-lockfile`
  on a copy of the root. With a workspace, that step would need the whole
  TUI dependency graph in the pub cache.
- Whether `dart pub global activate --source path` accepts a workspace
  member has not been verified for SDK 3.14. A plain package supports it.
- A git dependency on the root package carries the `workspace:` key into
  Flutter apps. That is harmless, but it is noise.

The cost of the path dependency is two `pub get` runs and two lockfiles. CI
runs both (section 11).

### 2.2 Target tree

```text
pubspec.yaml                   # flutter_agent_harness: deps crypto, path. No executables.
pubspec.lock                   # unchanged
analysis_options.yaml          # NEW: analyzer.exclude: [packages/**]
lib/                           # core library, unchanged; lib/cli/ removed
test/                          # core tests; test/cli/ and test/support/cli_terminal.dart move out
test/boundary_test.dart        # NEW: root stays TUI-free (W1)
test/adapter_isolation_test.dart  # updated paths (section 2.4)
example/                       # unchanged, byte-for-byte
tool/adapters.json             # unchanged
tool/pty_smoke.py              # NEW: PTY smoke driver for Linux and macOS (section 11.3)
.github/workflows/dart.yml     # updated (section 11.5)
packages/harness_cli/
  pubspec.yaml
  pubspec.lock                 # committed
  analysis_options.yaml        # optional; same strictness as root
  README.md                    # install, quickstart, keys, commands (moved from root README)
  bin/harness.dart             # entry point only
  lib/harness_cli.dart         # public: Harness, HarnessHost, Terminal, ClientFactory, runHarness
  lib/src/
    app/                       # frontend-neutral. Never imports nocterm.
      args.dart                # moved from lib/cli/args.dart (+ --plain)
      paths.dart               # moved
      config.dart              # moved (+ ui.mode, ui.ascii, ui.approvalArmMs)
      init.dart                # moved
      providers.dart           # moved; keeps // adapter:<family> markers
      scripted_client.dart     # moved
      host.dart                # moved; only app/ file touching stdin, stdout, Platform
      slash.dart               # moved parser + CommandSpec registry (palette metadata)
      controller.dart          # NEW: AgentController (section 5)
      interactions.dart        # NEW: ApprovalRequest, QuestionRequest, PauseRequest
      conversation.dart        # NEW: Conversation view model + reducer (section 4)
      diff.dart                # NEW: unified-diff parser -> DiffLine(kind, text, old/new line)
      format.dart              # NEW: displayText, target summaries, durations, token counts, cost
      history.dart             # NEW: prompt history (per workspace, in store)
      version.dart             # const harnessVersion = '0.2.0'
    plain/                     # the existing line REPL, re-hosted on AgentController
      repl.dart  prompts.dart  commands.dart  render.dart
    tui/                       # the ONLY directory that imports package:nocterm
      run_tui.dart             # runTui(): runApp wrapper, exit code, post-exit summary
      app.dart                 # HarnessApp (root StatefulComponent)
      keymap.dart              # KeyRouter: global bindings and dispatch order
      theme.dart               # HarnessTheme: color tokens, NO_COLOR and ASCII fallbacks
      header.dart              # HeaderBar
      viewport.dart            # ConversationViewport (ListView.builder + AutoScrollController)
      blocks/                  # UserBlock, AssistantBlock, ToolCard, DiffBox, CommandTail,
                               # NoticeLine, InfoCard, TurnUsageLine
      composer.dart            # Composer (TextField) + SlashPalette
      status_bar.dart          # StatusBar + Spinner
      overlays/                # ApprovalOverlay, QuestionOverlay, PauseOverlay,
                               # ListPicker, ModelPicker, TierPicker, RulesOverlay,
                               # SessionPicker, HelpOverlay, ConfirmDialog
  test/
    support/                   # FakeHost, TestTerminal (moved), pumpUntil, ScriptedGate
    app/                       # pure tests: controller, reducer, diff, format, history, slash
    plain/                     # existing test/cli/*.dart moved here, assertions unchanged
    tui/                       # testNocterm() component and app tests
    process/                   # compiled or `dart run` process tests, PTY smoke wrapper
    boundary_test.dart         # nocterm only in lib/src/tui; no dart:io output outside host.dart
    live_tui_test.dart         # @Tags(['live'])
```

`lib/src/tui` imports `app/`. `app/` never imports `tui/` or `plain/`. The
`plain` and `tui` directories never import each other.

### 2.3 `pubspec.yaml` files

Root (the only change is removing `executables`):

```yaml
name: flutter_agent_harness
description: A provider-neutral tool runtime for Dart hosts.
version: 0.1.0
environment:
  sdk: ^3.8.0
dependencies:
  crypto: ^3.0.6
  path: ^1.9.1
dev_dependencies:
  test: ^1.26.0
```

Root `analysis_options.yaml`:

```yaml
analyzer:
  exclude:
    - packages/**
```

The exclusion keeps root `dart analyze` independent of whether
`packages/harness_cli` has been through `pub get`. CI analyzes the
sub-package separately. Test W4 verifies that the exclusion is honored. If
the analyzer ignores it for nested packages, CI still passes because it
runs `pub get` in both packages before `analyze`. In that case, also remove
the exclusion and note it in the PR.

`packages/harness_cli/pubspec.yaml`:

```yaml
name: harness_cli
description: Interactive terminal coding agent for flutter_agent_harness.
version: 0.2.0
publish_to: none
environment:
  sdk: ^3.8.0
dependencies:
  flutter_agent_harness:
    path: ../..
  crypto: ^3.0.6
  nocterm: ^0.9.0
  path: ^1.9.1
dev_dependencies:
  test: ^1.26.0
executables:
  harness: harness
```

`nocterm` 0.9.0 requires Dart `>=3.5` and depends on `crypto ^3.0.3` and
`path ^1.9.0`. Both are compatible with the root's constraints. Its other
dependencies (`ffi`, `markdown`, `hotreloader`, `image`, `zmodem`,
`characters` and others) exist only in `packages/harness_cli/pubspec.lock`.
The CI SDK stays pinned at `3.14.2`.

### 2.4 Migration steps

These are mechanical moves. Do them first, in one commit, with no behavior
change:

1. `git mv lib/cli/*.dart packages/harness_cli/lib/src/app/`, except the
   REPL files. `repl.dart`, `prompts.dart` and `commands.dart` go to
   `lib/src/plain/`, and `render.dart` goes to `lib/src/plain/render.dart`.
   `harness_cli.dart` becomes `lib/harness_cli.dart`. Imports change from
   relative core imports (`../runtime.dart`) to
   `package:flutter_agent_harness/runtime.dart`.
2. `git mv bin/harness.dart packages/harness_cli/bin/harness.dart`, and
   change its import to `package:harness_cli/harness_cli.dart`.
3. `git mv test/cli/* packages/harness_cli/test/plain/` and
   `git mv test/support/cli_terminal.dart packages/harness_cli/test/support/`.
   Only the imports change. Every assertion stays identical, and these tests
   are the regression net for plain mode. Existing process tests use
   `Process.start(Platform.resolvedExecutable, ['bin/harness.dart', ...])`.
   That path still resolves, because `dart test` runs with
   `packages/harness_cli` as the working directory.
4. Remove `executables` from the root `pubspec.yaml`. Add root
   `analysis_options.yaml`.
5. Update `test/adapter_isolation_test.dart`:
   - The marker-filter list becomes `example/providers.dart` and
     `packages/harness_cli/lib/src/app/providers.dart`.
   - After the root `pub get`, `analyze` and `example/harness.dart providers`
     steps, run `dart pub get --offline --enforce-lockfile`,
     `dart analyze --fatal-infos` and `dart run bin/harness.dart providers`
     in `<copy>/packages/harness_cli`. Assert the same provider list as
     before.
   - Run `dart test -x live,isolation,pty` in `<copy>/packages/harness_cli`.
   - Keep the copy step on `git ls-files` so it includes the sub-package.
6. Move the root README section "Interactive CLI Quickstart" into
   `packages/harness_cli/README.md`. Leave a short pointer in the root README
   with the new install commands (section 3.3).
7. Run `dart format`, `dart analyze` and `dart test` in both packages. Every
   test must pass before any new code is written. This is gate G0.

`docs/interactive-cli.md` sections 9.3 and 10 describe the old paths. Do
not rewrite that document. This document supersedes those two sections.

## 3. Command line

### 3.1 Synopsis

```text
harness [--workspace DIR] [--store DIR] [--config FILE]
        [--model SPEC | --profile NAME] [--tier TIER]
        [--resume | --session ID] [--plain] [--color | --no-color]
harness init [...]          # unchanged, always line-based
harness providers | config path | config show   # unchanged, always line-based
harness --version | --help
```

`--plain` is the only new flag. It joins the switches in `args.dart`, and
`--help` lists it.

### 3.2 Choosing a front end

`Harness.run` selects the front end only for the bare `harness` command,
the conversation. Subcommands never start the TUI.

```text
mode = plain   if --plain
       plain   if !terminal.inputIsTerminal || !terminal.outputIsTerminal
       plain   if env TERM == 'dumb'
       plain   if config ui.mode == 'plain'
       tui     otherwise
```

- `ui.mode` is a new config key: `auto` (the default) or `plain`. The
  config cannot force the TUI on a non-TTY, because nothing could render it.
  `ui.mode: "tui"` is invalid and fails config validation.
- `Terminal` gains `bool get outputIsTerminal`. `IoTerminal` implements it as
  `stdout.hasTerminal`. Fakes return a constructor value.
- When the TUI is selected but `runApp` throws before the first frame, for
  example because the console mode cannot be set, `harness` prints this to
  stderr and continues in plain mode with the same arguments:
  `TUI unavailable (<reason>); using plain mode. Pass --plain to skip this check.`
  The test is F4.
- `NO_COLOR` and `--no-color` do not select plain mode. They select the
  monochrome theme (section 10.2).

### 3.3 Install and build

```sh
dart pub global activate --source path packages/harness_cli   # provides `harness`
harness init
harness                                     # TUI in a terminal
echo 'hello' | harness --model scripted     # plain mode, pipe
dart compile exe packages/harness_cli/bin/harness.dart -o harness
```

`harness --version` prints `harness 0.2.0`.

### 3.4 Exit codes

| Code | Meaning |
| --- | --- |
| 0 | Normal exit: `/exit`, `/quit`, `Ctrl+D`, `Ctrl+C` twice at idle, or end of input in plain mode |
| 1 | Startup or configuration error. The message goes to stderr, outside the alternate screen. |
| 130 | Forced exit: `Ctrl+C` while a cancellation is already in progress |

Plain-mode exit codes are unchanged.

## 4. State model

### 4.1 Layers

```text
nocterm components (tui/)  ──read──▶  TuiState (tui/app.dart: overlays, focus, palette, scroll)
            │                               │
            └──intents (submit, approve...)─▶ AgentController (app/controller.dart)
                                            │  owns: Settings, SessionStore, DurableSession?,
                                            │        profile, tier, ModelClient?, Cancellation?,
                                            │        Conversation (view model), pending interaction
                                            ▼
                                DurableSession.submit / RuleStore / Transcript (core)
```

`AgentController` is plain Dart. It exposes one `Stream<void> changes`
(broadcast) and synchronous getters. The TUI root listens, then calls
`setState`, at most once per 16 ms. A coalescing `Timer` makes sure a burst
of deltas costs one frame. The plain REPL uses the same controller with the
same `Prompter` callbacks it uses today.

### 4.2 `AgentController` surface

```dart
class AgentController {
  AgentController(Settings config, Directory workspace, {required Clock clock});
  // Read model
  Conversation get conversation;          // items, see 4.3
  ControllerPhase get phase;              // idle | running | cancelling | paused | awaitingInteraction
  Interaction? get pending;               // ApprovalRequest | QuestionRequest | PauseRequest
  HeaderInfo get header;                  // workspace, profile label, provider/model, tier, sessionId?, isolation
  UsageInfo get usage;                    // turn and session tokens, optional cost estimate
  Duration? get turnElapsed;
  List<String> get startupNotices;        // config warnings, recovery and pause notices
  Stream<void> get changes;

  // Intents
  Future<void> start();                   // profile selection, --resume/--session, notices
  Future<void> submit(String text);       // user message; rejected unless phase == idle
  Future<CommandResult> command(String line);   // slash command, returns structured result
  void interrupt();                       // Ctrl+C semantics, see 7.4
  Future<void> resolvePause(PauseAction a);     // addTokens(n) | addCost(x) | retry | stop | leave
  // Pickers
  List<ModelChoice> modelChoices();  List<ProviderChoice> providerChoices();
  List<SessionRow> sessionRows();    List<RuleRow> ruleRows();
  Future<void> selectModel(String spec);  void setTier(String tier);
  Future<void> openSession(String id);    Future<void> revoke(String id);
  Future<ContextReport> compact({required bool now});
}
```

`ApprovalRequest`, `QuestionRequest` and `PauseRequest` each carry a
`Completer` and a fully computed, display-ready summary (section 6). The
controller's `PolicyOptions.decide` and `promptQuestion` callbacks publish
the request, then await the completer. The front end completes it.
Cancelling the turn completes any pending approval with `deny` and any
pending question with `null`.

`CommandResult` is a sealed type, so no front end parses text:

| Result | Produced by | TUI rendering | Plain rendering |
| --- | --- | --- | --- |
| `InfoResult(title, rows)` | `/status`, `/config`, `/compact` | `InfoCard` in the viewport | key: value lines, same text as today |
| `ListResult(kind)` | `/model`, `/provider`, `/tier`, `/rules`, `/sessions`, `/help` with no argument | opens the matching overlay | today's listing text |
| `NoticeResult(text, level)` | switches, revokes, `/new`, `/resume`, errors | `NoticeLine` | one line, same text as today |
| `ExitResult` | `/exit`, `/quit` | leaves the app | `Bye.` |

The plain renderer must produce byte-identical output to today's REPL for
every existing plain test, so tests under `test/plain/` keep passing
unchanged.

### 4.3 Conversation view model (`app/conversation.dart`)

```dart
sealed class Item { String get id; }
class UserItem      (id, text, {bool queued})
class AssistantItem (id, markdown, {bool streaming, bool discarded})
class ToolItem      (id = toolCallId, name, summary, ToolStatus status,
                     List<DiffLine>? diff, Ring<String> tail /*last 5 lines*/,
                     int? pid, int? exitCode, Duration? elapsed, String? resultSummary,
                     ApprovalOutcome? approval)
class NoticeItem    (id, text, NoticeLevel level)       // info | success | warning | error
class InfoItem      (id, title, List<(String, String)> rows)   // view-only
class UsageItem     (id, turnTokensIn, turnTokensOut, sessionTokens, cost?)
enum ToolStatus { proposed, awaitingApproval, running, succeeded, failed, denied, cancelled, interrupted }
```

`Conversation.apply(Json event)` is the single reducer. It is pure and
deterministic, so it is unit-testable without nocterm.

| Event | Effect |
| --- | --- |
| `runStarted` | Append `UserItem(message)` unless `resume`. Start the turn clock. |
| `textDelta` (live `onDelta`) | Append to the open `AssistantItem`, or open one with `streaming: true`. |
| `modelAttemptFailed` / `modelAttemptAborted` with `disposition: retry` | Mark the open `AssistantItem` `discarded`. It renders struck through and dim, with `partial response discarded; retrying`. |
| `modelResponded` | Close streaming. On replay, where there are no deltas, create the `AssistantItem` from `text` (kind `answer`) or `content` (call preamble). |
| `toolProposed` | Append `ToolItem(status: proposed, summary: targetSummary(name, args))`. |
| `approvalRequested` / `effectPreviewed` | Set `diff = parseUnifiedDiff(e['diff'])`. `approvalRequested` also sets `awaitingApproval`. |
| `approvalDecided` | Set the approval outcome (once, session, workspace or denied). A denial sets `denied`. A rule or grant ID adds a `NoticeItem`: `Granted. Revoke with /rules.` |
| `toolStarted` | `running`, and start the per-card clock. |
| `jobSpawned` | Set `pid`. |
| `jobProgress` | Push `lastLine` into `tail` if it differs from the previous entry. Update `elapsed`. |
| `toolFinished` | `succeeded` or `failed`, using `toolResult()` (moved from `render.dart`), `exitCode` and `durationMs`. |
| `toolReconciled` | `succeeded` or `interrupted` with the reconcile summary. |
| `compactionStarted` / `compactionCommitted` / `compactionFailed` | `NoticeItem`: `Compacting context...`, `Context compacted.` or a warning. |
| `runPaused` | `NoticeItem(warning)` with the reason phrase. The controller opens a `PauseRequest`. |
| `runFinished` | Close any open items. Add a `NoticeItem` for `cancelled` or a failed status (`Turn cancelled.`, or `Turn failed: <reason>`), then a `UsageItem`. |

On replay (resume), `Conversation.replay(Transcript)` folds the journal rows
through the same `apply`. Usage items are recomputed per turn. Test S3
asserts that the live view and the replayed view of the same session match
after the turn, except for spinner and elapsed time.

### 4.4 `TuiState` (view-local state, never persisted)

| Field | Type | Notes |
| --- | --- | --- |
| `overlays` | `List<OverlaySpec>` | A stack. The top one owns focus. |
| `composer` | `TextEditingController` | Kept across overlays and turns. |
| `queued` | `String?` | One message typed during a running turn (7.3). |
| `palette` | `PaletteState?` | Open while the composer text is a slash command prefix. |
| `history` | `PromptHistory` | Cursor and draft, section 7.2. |
| `verbose` | `bool` | `Ctrl+O`. Expands every diff and command tail. |
| `stuck` | `bool` | Mirrors `AutoScrollController.isAutoScrollEnabled`. |
| `exitArmedUntil` | `DateTime?` | Double `Ctrl+C` at idle. |
| `toast` | `(String, DateTime)?` | Transient hint in the status bar, 2 s. |

## 5. Screen layout and component hierarchy

### 5.1 Regions

```text
┌ harness · my-app · sonnet (anthropic/claude-sonnet-5-5) · SEMI-AUTO · #3f9a12c4 · no sandbox ┐  HeaderBar (1 row)
│                                                                                               │
│ › Fix the failing test in lib/parse.dart                                                      │  UserBlock
│                                                                                               │
│ I'll read the file first.                                                                     │  AssistantBlock (MarkdownText)
│                                                                                               │
│ ✓ read_file  lib/parse.dart  · 120 lines                                                      │  ToolCard (collapsed)
│ ● edit_file  lib/parse.dart  · +2 −1                                       awaiting approval  │  ToolCard
│   ┌──────────────────────────────────────────────────────────────────────────────────────┐   │
│   │ @@ -14,7 +14,8 @@                                                                    │   │  DiffBox
│   │   final parts = line.split(',');                                                     │   │
│   │ - return parts.first;                                                                │   │
│   │ + if (parts.isEmpty) return '';                                                      │   │
│   │ + return parts.first.trim();                                                         │   │
│   └──────────────────────────────────────────────────────────────────────────────────────┘   │
│ ⠹ run_command  $ dart test test/parse_test.dart  · pid 4182 · 6.2s                            │  ToolCard (running)
│   │ 00:03 +12: parse handles empty input                                                     │  CommandTail
│   │ 00:04 +13: parse trims whitespace                                                        │
│                                                                    ↓ 3 new lines (End)        │  unstick indicator
├───────────────────────────────────────────────────────────────────────────────────────────────┤
│ /mo                                                                                           │  Composer
│ ▸ /model      List or switch models                                                           │  SlashPalette (above composer when open)
├───────────────────────────────────────────────────────────────────────────────────────────────┤
│ ⠹ Running 18s · 12.4k tokens · USD 0.031 · Ctrl+C cancel · /help · Esc close                  │  StatusBar (1 row)
└───────────────────────────────────────────────────────────────────────────────────────────────┘
```

The outer box drawing is illustrative. The real layout has no outer border,
so every column is available for content.

### 5.2 Component tree (nocterm)

```text
HarnessApp (StatefulComponent; owns TuiState; subscribes to controller.changes)
└─ Focusable(focused: false, onKeyEvent: keyRouter.root)   // backstop for synthetic Ctrl+C (7.1)
   └─ LayoutBuilder                       // width/height → compact modes, too-small screen
      └─ Stack
         ├─ Column
         │  ├─ HeaderBar                   (SizedBox height 1, Row of Text spans)
         │  ├─ Expanded
         │  │  └─ ConversationViewport     (ListView.builder + AutoScrollController,
         │  │                               itemBuilder → UserBlock | AssistantBlock | ToolCard |
         │  │                               NoticeLine | InfoCard | TurnUsageLine)
         │  ├─ SlashPalette?               (Container with BoxDecoration border, ≤ 8 rows)
         │  ├─ Divider
         │  ├─ Composer                    (TextField(maxLines: 8, minLines: 1, focused: overlays.isEmpty))
         │  └─ StatusBar                   (SizedBox height 1)
         └─ for each overlay in overlays:  // bottom → top
            Positioned/Center + ModalBarrier
            └─ Container(BoxDecoration(border: BoxBorder.all(style: rounded/bold)))
               └─ ApprovalOverlay | QuestionOverlay | PauseOverlay | ListPicker variants |
                  HelpOverlay | ConfirmDialog
```

- Overlays live in a `Stack` that `HarnessApp` controls directly. They do
  not go through `Navigator` or `Overlay.of`. State stays in one place, and
  focus is decided by a pure function of `TuiState` (section 7.1), which
  keeps tests deterministic.
- Each overlay is a `StatefulComponent` wrapped in
  `Focusable(focused: isTop, onKeyEvent: ...)`. Each overlay keeps its own
  highlighted index and its text field.
- The viewport uses `ListView.builder(controller: autoScroll, itemCount: n,
  itemBuilder: ...)`. Items are keyed with `ValueKey(item.id)`, so a
  streaming `AssistantBlock` rebuilds alone.

### 5.3 HeaderBar

The bar fields, from left to right:

1. App name: `harness`
2. Workspace basename. Its tooltip text appears in `/status`.
3. Model label: the profile name, then `(provider/model)` when it differs.
   An ad-hoc model shows as `provider/model`.
4. Tier badge, in reverse video:
   - `SAFE`: green
   - `SEMI-AUTO`: yellow
   - `YOLO`: red, bold
5. `#` followed by the first 8 characters of the session ID, or `new` when
   no session exists yet.
6. `no sandbox`, dim yellow. It appears only when `isolation['available']`
   is false, which is the case on every current platform. The full
   `isolationWarning` text appears in `/status` and once as a startup
   `NoticeItem`.

On a narrow terminal, fields drop in this order:

- `no sandbox` shortens to `!sbx`.
- The workspace name truncates with `…`.
- The model shows only the profile name.
- The session ID is hidden.

The tier badge and app name never drop.

The header never shows the base URL, the API key variable, the store path
or any secret.

### 5.4 Conversation blocks

| Block | Rendering |
| --- | --- |
| `UserBlock` | `›` followed by the text, bold. Multi-line text keeps its lines, indented by 2. A queued message shows a dim `queued` suffix. |
| `AssistantBlock` | `MarkdownText(displayText(markdown))`. Fenced code blocks, inline code, headings, lists, bold, italic, links (`text [url]`), tables and block quotes come from `MarkdownText`. While streaming, a trailing dim `▍` appears, and an unclosed code fence is closed for rendering only (`closeOpenFence`), so half-received code still renders as code. A discarded attempt renders dim with a line-through decoration. |
| `ToolCard` | Header row: status glyph (spinner, `✓`, `✗`, `⊘` denied, `■` cancelled, `!` interrupted), tool name (bold), target summary, metadata (`· +3 −1`, `· pid 4182 · 6.2s`, `· exit 0 · 12.3s`). The status label is right-aligned: `awaiting approval`, `denied`, `cancelled`. |
| `DiffBox` | For `write_file` and `edit_file`: a bordered box with the gutter `+`, `−` or a space, lines green or red, hunk headers cyan, file headers dim. It shows at most `ui.diffPreviewLines` (default 40) lines, then `… N more lines · Ctrl+O to expand`. Collapsed by default after the tool finishes (header only, with `+a −b` counts), and expanded while awaiting approval or when `verbose` is set. A new file shows `new file · N lines` with the first lines as additions. |
| `CommandTail` | For `run_command` while running: the last 5 distinct `lastLine` values, dim, prefixed by `│`. When it finishes, the tail collapses to the final line, and `exit N` shows green for 0 and red otherwise. |
| `NoticeLine` | One line with a level glyph: `·` info (dim), `✓` success (green), `!` warning (yellow), `✗` error (red). |
| `InfoCard` | A titled box with two aligned columns (key, value). Used for `/status`, `/config` and `/compact`. |
| `TurnUsageLine` | Dim and right-aligned: `↑ 1.2k ↓ 340 · session 12.4k · USD 0.031 (estimate)`, or `usage not reported by provider`. |

Target summary rules (`format.dart`, `targetSummary(name, args)`):

| Tool | Summary |
| --- | --- |
| `read_file` | `path` (+ `lines a–b` when the read is ranged) |
| `write_file` | `path` |
| `edit_file` | `path` |
| `list_dir` | `path` or `.` |
| `search_text` | `"query"` (+ `in path`) |
| `run_command` | `$ executable args…`, each argument shell-quoted for display only, truncated to the width |
| `ask_user` | the question text, first line |
| other | first string argument, or nothing |

### 5.5 Composer and SlashPalette

- The composer is a `TextField(controller: composer, maxLines: 8, minLines: 1,
  focused: overlays.isEmpty, placeholder: ..., onSubmitted: ..., onKeyEvent: keyRouter.composer)`.
  It grows to 8 rows, then scrolls internally.
- The placeholder text changes with the phase:
  - Idle: `Ask harness to read, change or run code · / for commands`
  - Running: `Type to queue a follow-up · Ctrl+C to cancel`
  - Paused and deferred: `Turn paused · Enter on empty input to review`
- The palette opens while the text matches `^/\S*$`, that is, a single line
  that starts with `/` and has no space yet. It lists the `CommandSpec`
  entries whose name starts with the typed prefix. When no name matches by
  prefix, it lists entries whose name is within edit distance 2. Each entry
  shows the name, a usage hint and a one-line description. The highlighted
  entry starts at the first match.
  - `Up` and `Down` move the highlight and override history while the
    palette is open.
  - `Tab` completes the highlighted name and adds a space when the command
    takes an argument.
  - `Enter` runs the highlighted command when the typed text is a strict
    prefix of it. A command with no argument runs, and a command with an
    optional argument opens its overlay. When the typed text is already a
    full command name, `Enter` runs it as typed.
  - `Esc` closes the palette and keeps the text.
- `//text` sends `/text` as a message. This matches plain mode.

`CommandSpec` lives in `app/slash.dart` and is shared with `/help` and plain
mode:

```dart
const commandSpecs = [
  CommandSpec('/help', '', 'Show commands and key bindings'),
  CommandSpec('/model', '[PROFILE|PROVIDER/MODEL]', 'Pick or switch the model', overlay: true),
  CommandSpec('/provider', '[NAME]', 'Pick or switch the provider', overlay: true),
  CommandSpec('/tier', '[safe|semi_auto|yolo]', 'Change the permission tier', overlay: true),
  CommandSpec('/rules', '[list|revoke ID]', 'Review and revoke permissions', overlay: true),
  CommandSpec('/sessions', '', 'Pick a workspace session to resume', overlay: true),
  CommandSpec('/new', '', 'Start a fresh conversation'),
  CommandSpec('/resume', 'ID', 'Open a workspace session'),
  CommandSpec('/status', '', 'Show session, model and usage'),
  CommandSpec('/config', '', 'Show effective configuration'),
  CommandSpec('/compact', '[now]', 'Inspect or compact context'),
  CommandSpec('/resolve', 'CALL [--terminate]', 'Reconcile an interrupted effect'),
  CommandSpec('/exit', '', 'Leave harness'),
  CommandSpec('/quit', '', 'Leave harness', hidden: true),
];
```

`parseSlash` and `slashUsage` derive from this list. Grammar and errors are
unchanged, including `Unknown command /modle. Did you mean /model?`.

### 5.6 StatusBar

Left side:

| State | Text |
| --- | --- |
| Idle | `Ready` |
| Running | spinner + `Running 18s` (whole seconds, `1m 05s` after 60 s) |
| Cancelling | `Cancelling… (Ctrl+C again to force quit)` |
| Awaiting approval | `Waiting for approval` |
| Awaiting answer | `Waiting for your answer` |
| Paused | `Paused: token budget reached` |

The middle shows session tokens, compacted to `12.4k`. When the profile has
`prices`, it adds `· USD 0.031`, using the profile's `prices.currency` code.
The value is an estimate, the same as plain mode. A queued message adds `· 1 queued`.

The right side shows key hints for the current context:

| Context | Hints |
| --- | --- |
| Idle | `Enter send · Ctrl+J newline · / commands · Ctrl+D exit` |
| Running | `Ctrl+C cancel · /help · Esc close` |
| Overlay | that overlay's own hints |

A toast, such as `Press Ctrl+C again to exit` or
`Model switched; applies from the next message`, replaces the hints for 2 s.

The spinner runs on one `Timer.periodic(100 ms)` owned by `HarnessApp`. The
timer runs only while `phase` is `running` or `cancelling`. Frames are
`⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏`, or `| / - \` in ASCII mode. Tests construct the app with
`animate: false`. The spinner then shows a static `*` and no timer runs, so
`pumpAndSettle` can settle.

### 5.7 Too-small terminal

Below 40 columns or 10 rows, `HarnessApp` renders only this centered text:
`Terminal too small (need 40×10, have W×H). Resize or use --plain.` Input
stays live. `Ctrl+C` still cancels and exits, and turns keep running.

## 6. Interaction overlays

Every overlay has a titled border, a body, and an option list or field.
Every overlay shows its key hints in its bottom border and in the status
bar. No overlay ever shows raw JSON.

### 6.1 Shared list behavior (`ListPicker`)

| Key | Action |
| --- | --- |
| `Up` / `Down` (also `k` / `j` when no filter field) | move the highlight |
| `PageUp` / `PageDown` / `Home` / `End` | jump |
| `1`–`9` | choose the item with that number directly, in lists of 9 or fewer items |
| `Enter` | choose the highlighted item |
| `Esc` | close with no effect |
| printable text | filters by substring, case-insensitive, in pickers that have a filter field (sessions, models) |

Disabled rows render dim with a reason and cannot be chosen. One example is
a profile whose key is not set.

### 6.2 ApprovalOverlay

The controller builds `ApprovalView` from the `approvalRequested` event:

```text
╭─ Approval required ─────────────────────────────────────────────╮
│ The agent wants to edit a file.                                  │
│                                                                  │
│   Role     agent                                                 │
│   Tool     edit_file                                             │
│   Target   lib/parse.dart                                        │
│   Change   +2 −1                                                 │
│   Tier     SAFE                                                  │
│                                                                  │
│ ┌ diff ────────────────────────────────────────────────────────┐ │
│ │ @@ -14,7 +14,8 @@ …                                           │ │
│ └──────────────────────────────────────── d: full diff ────────┘ │
│                                                                  │
│ ▸ [y] Yes, once                                                  │
│   [s] Yes, for this session    edits to lib/parse.dart           │
│   [a] Always in this workspace edits to lib/parse.dart · saved   │
│   [n] No, deny                                                   │
╰─ ↑↓ select · Enter confirm · y/s/a/n · d diff · Esc deny ────────╯
```

The sentence and target come from the tool:

| Tool | Sentence | Target |
| --- | --- | --- |
| `write_file` | `The agent wants to write a file.` | the path |
| `edit_file` | `The agent wants to edit a file.` | the path |
| `run_command` | `The agent wants to run a command.` | `$ executable args…`, with `in <cwd relative to workspace>` |

Scope text for `[s]` and `[a]`:

| Resource kind | Scope text |
| --- | --- |
| `path` | `edits to <path>` |
| `command` | ``runs of `<resolved> <argsPrefix…>` in <cwd>`` |

`[a]` adds `· saved, revoke with /rules`.

Options:

- `[s]` appears only when `offers` contains `session`.
- `[a]` appears only when `offers` contains `workspace`, the bounded case.
  `[a]` is never shown for an unbounded command prefix, because the core
  does not offer it then.
- Option letters for options that are not offered do nothing.

Keys:

| Key | Effect |
| --- | --- |
| `y` | once |
| `s` | session |
| `a` | workspace |
| `n` | deny |
| `Esc` | deny |
| `Enter` | the highlighted option, initially `[y]` |
| `d` | toggles a full-height diff view inside the overlay, scrolled with `Up`, `Down`, `PageUp` and `PageDown` |
| `Ctrl+C` | denies and cancels the turn (7.4) |

**Arming (U4).** For `ui.approvalArmMs` (default 400, range 0–2000) after
the overlay first renders, every key except `Ctrl+C` and `d` is ignored. The
option list shows dim with `…` in place of the highlight marker. Keystrokes
already sitting in the input buffer when the overlay opened are dropped and
are never replayed into the composer. The test is A2. `Clock` is injected,
and tests pass `approvalArmMs: 0` or advance the fake clock.

When the decision is made:

- The overlay closes.
- The `ToolCard` records the outcome.
- A decision that saved a rule or grant adds a `NoticeLine`:
  `Allowed edits to lib/parse.dart for this workspace. Revoke with /rules.`

An approval request can arrive while the user is scrolled up. The overlay
opens regardless, and the viewport scrolls the card into view behind it
(`ensureIndexVisible`).

### 6.3 QuestionOverlay (`ask_user`)

```text
╭─ The agent has a question ───────────────────────────────────────╮
│ Which database should the migration target?                       │
│                                                                   │
│ ▸ 1. PostgreSQL                                                   │
│   2. SQLite                                                       │
│   3. Decline to answer                                            │
╰─ ↑↓ select · Enter answer · 1-9 · Esc answer later ───────────────╯
```

- With options, the overlay lists every option, then `Decline to answer`.
  `Enter`, or the option's number, answers `{choice: id}` immediately, and
  the turn resumes.
- Without options, it shows a single-line `TextField` inside the overlay.
  The field is multi-line when the text is long, with `Ctrl+J` for a
  newline. `Enter` answers `{text: redact(value)}` when the value is not
  empty. The `Decline to answer` row sits below the field. `Tab` moves focus
  between the field and the row.
- The question text renders through `MarkdownText`.
- `Esc` means "answer later". The overlay returns `null`, the runtime
  pauses the turn with `awaitingAnswer` (existing behavior), and the
  controller marks the pause deferred. The status bar shows
  `Paused: waiting for your answer`. `Enter` on an empty composer, or a new
  `/sessions` resume, reopens the overlay through the pause flow (6.4).
- `Ctrl+C` cancels the turn, the same as plain mode.

### 6.4 PauseOverlay (budgets and other pauses)

The controller opens this overlay whenever the session has a
`Transcript.pause` and the pause is not deferred. That happens at startup,
after a turn, and after `/resume`.

```text
╭─ Turn paused: token budget reached ──────────────────────────────╮
│ The turn used 48,210 tokens of its 50,000 token budget.           │
│                                                                   │
│ ▸ [t] Add tokens  [ 10000      ]                                  │
│   [x] Stop this turn                                              │
│   [Esc] Leave paused                                              │
╰─ ↑↓ select · Enter confirm · t/x · Esc leave paused ──────────────╯
```

Each pause reason has its own body text and options:

| Reason | Body | Options |
| --- | --- | --- |
| `tokenBudget` | tokens used and the limit | `[t] Add tokens [n]` (editable, default = the turn's declared budget, or 10000), `[x] Stop` |
| `costBudget` | estimated cost and the limit, in currency | `[c] Add budget [x.xx]` (default = the declared limit), `[x] Stop` |
| `providerUnavailable`, `contextOverflow`, `deadline`, `stall` | the reason phrase from `prompts.dart`, plus the last provider error with secrets redacted | `[r] Retry`, `[x] Stop` |
| `awaitingAnswer` | none, because this reason opens `QuestionOverlay` instead | |

- An invalid number shows an inline error and keeps the overlay open.
- `Esc` leaves the turn paused. The controller sets `deferredPause`. The
  status bar shows `Paused: <phrase>`, and `Enter` on an empty composer
  reopens the overlay.
- Sending a new message while a pause is deferred keeps today's plain-mode
  behavior, delegated to the controller.

### 6.5 ModelPicker (`/model`, `/provider`)

```text
╭─ Model ──────────────────────────────────────────────── filter: _ ╮
│   PROFILES                                                         │
│ ● sonnet     anthropic/claude-sonnet-5-5   ANTHROPIC_API_KEY ✓     │
│ ▸ fast       openai/gpt-4.1-mini           OPENAI_API_KEY ✓        │
│   gem        gemini/gemini-2.5-flash       GEMINI_API_KEY ✗ not set│
│   PROVIDER DEFAULTS                                                │
│   openai-responses/gpt-4.1-mini            OPENAI_API_KEY ✓        │
│   Custom model…  (type provider/model)                             │
╰─ ↑↓ select · Enter switch · type to filter · Esc close ────────────╯
```

- `●` marks the active entry.
- Key status shows only the variable name and whether it is set. The value
  is never shown.
- Rows whose key is not set are disabled, with the reason
  `set ANTHROPIC_API_KEY first`. `scripted` is always enabled.
- `Custom model…` opens an inline `TextField`. `Enter` runs
  `selectModel(text)` and uses the same grammar as `/model PROVIDER/MODEL`.
- `Enter` switches immediately.
  - Idle: the switch applies to the next message.
  - Running: the switch is accepted, and a toast says
    `applies from the next message`.
  - On failure (an unknown provider, or `ClientFactory.build` throws), the
    error shows inline in the overlay, and the overlay stays open.
- `/provider` opens the same picker filtered to the provider-default
  section.
- `/model NAME` with an argument switches without opening the overlay, and
  a `NoticeLine` confirms it.

### 6.6 TierPicker (`/tier`)

```text
╭─ Permission tier ────────────────────────────────────────────────╮
│ ● SAFE        Ask before every file write and every command       │
│ ▸ SEMI-AUTO   Write files without asking; ask before commands     │
│   YOLO        Write files and run commands without asking         │
╰─ ↑↓ select · Enter apply · Esc close ─────────────────────────────╯
```

The descriptions come from the same table that `/tier` prints today:
`write: ask|allow`, `exec: ask|allow`. Choosing `YOLO` asks for
confirmation first. A `ConfirmDialog` says:
`YOLO runs commands without asking. Commands are not sandboxed on this system. Enable YOLO? [y/N]`.
Only `y` confirms. The new tier applies from the next message, and the
header badge updates immediately.

### 6.7 RulesOverlay (`/rules`)

```text
╭─ Permissions ────────────────────────────────────────────────────╮
│   SCOPE      TOOL         TARGET                         ID       │
│ ▸ workspace  edit_file    lib/parse.dart                 9c1e2a40 │
│   workspace  run_command  dart test …  (cwd .)           1b7f0c22 │
│   session    run_command  dart analyze  (cwd .)          g:44e1aa │
╰─ ↑↓ select · r revoke · Esc close ────────────────────────────────╯
```

Rows come from `RuleStore.list()` and `sessionGrants(rows)`. They show:

- the scope: `workspace` (saved rule) or `session` (grant)
- the tool family
- a readable target (a path, or a command with its argument prefix and a
  cwd relative to the workspace)
- the first 8 characters of the ID

Each row has a detail line with the creation time when the rule has one.
`r` or `Delete` opens `ConfirmDialog`: `Revoke permission for edits to lib/parse.dart? [y/N]`.
A confirmed revoke calls `controller.revoke(id)`, which handles both kinds.

While a turn is active, `r` shows the inline message
`Revoking is available when the agent is idle.` (U3). With no rules, the
overlay shows `No saved rules or session grants.` The overlay never shows
JSONL.

`/rules revoke ID` still works without the overlay.

### 6.8 SessionPicker (`/sessions`)

```text
╭─ Sessions in my-app ─────────────────────────────── filter: _ ───╮
│   ID        UPDATED      TURNS  STATUS        FIRST MESSAGE       │
│ ● 3f9a12c4  2 min ago       4   idle          Fix the failing te… │
│ ▸ 8d0e771b  yesterday      12   paused: cost  Add a CSV exporter… │
│   a51c09e3  Nov 28          1   interrupted   Upgrade dependenci… │
╰─ ↑↓ select · Enter resume · type to filter · Esc close ───────────╯
```

The rows are the same data as plain-mode `/sessions`, sorted most recent
first, and `●` marks the current session. `Enter` runs
`controller.openSession(id)`:

1. The viewport is replaced by the replayed conversation (4.3).
2. A `NoticeLine` says `Resumed session 8d0e771b (12 turns).`
3. A pause, if any, opens its overlay.

This is disabled while a turn is active (U3). A session held by another
process shows the `SessionBusy` message inline.

### 6.9 HelpOverlay (`/help`, `?` on an empty composer)

The overlay has two sections:

- **Commands:** from `commandSpecs`, with `hidden` entries excluded.
- **Keys:** the table in 7.5.

Scroll with `Up`, `Down`, `PageUp` and `PageDown`. Close with `Esc`.

### 6.10 Info cards (`/status`, `/config`, `/compact`)

These cards are appended to the viewport as `InfoItem`. They are not
overlays, so they stay in the scrollback for reference.

| Card | Rows |
| --- | --- |
| `/status` | workspace, store, session, profile, model, endpoint and kind, streaming, tier, rules count, grants count, session tokens, cost, last compaction, isolation |
| `/config` | the config file and its source, the store and its source, the default profile, warnings, then one row per profile (`name  provider/model  tier  stream  KEY_VAR set\|not set  endpoint native\|gateway`) |
| `/compact` | the context report fields from `inspectContext`, with friendly labels: window, estimated tokens, reserved output, items, last compaction |

All values are redacted. `/config` shows profile fields, not the raw JSON
document.

`/compact now` adds a `NoticeLine` while it runs (`Compacting context...`)
and an `InfoCard` with the new report.

## 7. Keyboard and focus

### 7.1 Focus

Exactly one component is focused, and focus is a pure function of state:

```text
focusTarget = overlays.isNotEmpty ? overlays.last
            : composer
```

The palette is not focusable. The composer's `onKeyEvent` routes `Up`,
`Down`, `Tab`, `Enter` and `Esc` to it while it is open. When an overlay
closes, focus returns to the composer, and the composer text is preserved.

`nocterm`'s `TextField` does not take focus on its own, so `focused:` is
always passed explicitly.

Key dispatch does not depend on how `nocterm` bubbles events, which has not
been verified. The focused leaf's handler (the composer's
`TextField.onKeyEvent` or the top overlay's `Focusable.onKeyEvent`) first
calls `keyRouter.global(event)` for the bindings in 7.4 and 7.5, then
handles its own keys. The root `Focusable` is a backstop for the synthetic
`Ctrl+C` that `nocterm` routes on its SIGINT and shutdown path. A
`Ctrl+C` that both paths see within 50 ms counts once.

### 7.2 Composer keys

| Key | Action |
| --- | --- |
| `Enter` | Submit. An empty or whitespace-only composer does nothing, unless a pause is deferred, in which case it reopens the pause overlay. During a running turn it queues the message (7.3). |
| `Shift+Enter`, `Ctrl+J`, `Alt+Enter` | Insert a newline. `nocterm` maps these when `maxLines != 1`. `Shift+Enter` needs a terminal that supports the kitty keyboard protocol. `Ctrl+J` works everywhere, so hints show `Ctrl+J`. |
| `\` + `Enter` | When the text ends with a backslash, the backslash is replaced by a newline and nothing is submitted. This matches plain mode and helps terminals where Shift+Enter is not distinct. |
| `Up` / `Down` | Navigate history, but only when the composer is a single line, the cursor is on the first line (`Up`) or the last line (`Down`), and the palette is closed. Otherwise the keys move the cursor. Leaving history restores the in-progress draft. |
| `Ctrl+U` | Clear the composer. |
| Paste | Bracketed paste inserts verbatim, newlines included, and never submits. Pasted text over 10,000 characters shows a toast `Pasted N lines`. |
| `?` | When the composer is empty, opens HelpOverlay. Otherwise it inserts `?`. |
| `/` | When the composer is empty, starts the palette. |

History is stored per workspace in `<store>/history/<sha256(workspace)>.jsonl`,
using `crypto` (declared directly in `harness_cli`). It is append-only and holds
at most 500 entries. Text is redacted before it is written. Slash commands
are recorded. Messages that start with a space are not recorded, like
shells. History is never written into the workspace.

### 7.3 Typing while the agent works

The composer stays editable during a turn. `Enter` stores the text as
`queued`: the composer clears, and a dim `UserItem(queued: true)` appears.
Only one message can be queued. A second `Enter` replaces the first and
shows a toast `Replaced queued message`.

When the turn finishes with status `completed`, the queued message is
submitted. On `cancelled`, `failed` or `paused`, it returns to the composer,
and nothing is sent. `Ctrl+U` with an empty composer clears the queue.

Slash commands typed during a turn run immediately if they are read-only
(`/status`, `/config`, `/help`, `/rules`, `/sessions` view, `/model`,
`/provider` and `/tier`, which apply next turn). Write commands are refused
with a `NoticeLine`: `Wait for the turn to finish, or press Ctrl+C to cancel it.`

### 7.4 Ctrl+C, Ctrl+D and Esc

`nocterm` delivers `Ctrl+C` as a `KeyboardEvent`:

- A raw `0x03` byte arrives as `LogicalKey.keyC` with `ctrl`.
- On the SIGINT and shutdown path, the binding synthesizes the same event
  and routes it through the tree.

If any component returns `true`, `nocterm` does not shut down. `HarnessApp`
therefore handles `Ctrl+C` in `KeyRouter.root` and always consumes it. The
TUI never relies on `ProcessSignal.sigint.watch()`.

| State | `Ctrl+C` | `Esc` | `Ctrl+D` |
| --- | --- | --- | --- |
| Idle, composer has text | clear composer | close palette, if open | delete char (no-op at end) |
| Idle, composer empty | first press: toast `Press Ctrl+C again to exit` for 2 s; second press within 2 s: exit 0 | re-stick viewport to bottom | exit 0 |
| Running, no overlay | `controller.interrupt()` → cancel the turn and any `run_command` job; status `Cancelling…` | re-stick viewport | ignored |
| Cancelling | force exit 130 (journal flushed by `DurableSession` writes; the terminal is restored by `shutdownApp`) | — | ignored |
| Approval overlay | deny + cancel the turn | deny | ignored |
| Question overlay | cancel the turn | answer later | ignored |
| Pause overlay | leave paused + close | leave paused | ignored |
| Picker, help, confirm overlays | close overlay | close overlay | ignored |

Exiting means:

1. `controller.dispose()`, which awaits any in-flight journal write.
2. `shutdownApp(code)`. It restores the cursor, mouse tracking, the kitty
   keyboard mode and the alternate screen, and leaves raw mode.
3. `runApp` returns, which takes up to about 1 s because of `nocterm`'s
   shutdown poll.
4. `runTui` writes the post-exit summary to the normal screen, so it stays
   in scrollback:

   ```text
   Session 3f9a12c4 saved (4 turns, 12.4k tokens). Resume with: harness --resume
   ```

   When no session was created, the summary is `Bye.`

5. `runTui` returns the exit code to `bin/harness.dart`, which flushes
   stdout and calls `exit(code)`.

Spike S0 (section 13) must confirm that `backend.requestExit` does not call
`exit()` itself before `runApp` returns. If it does, `runTui` passes
`runApp(backend:)` a wrapper around the default backend. The wrapper
records the exit code instead of exiting, so steps 4 and 5 still run after
the terminal is restored. Test X6 checks the order.

### 7.5 Global keys

| Key | Action |
| --- | --- |
| `PageUp` / `PageDown` | scroll the viewport one page |
| `Shift+Up` / `Shift+Down` | scroll the viewport 3 lines (when the terminal reports Shift) |
| `Ctrl+Home` / `Ctrl+End`, `End` on an empty composer | top / bottom (re-stick) |
| Mouse wheel | scroll 3 lines (`nocterm` `ListView` default) |
| `Ctrl+O` | toggle verbose (expand all diffs and command tails) |
| `Ctrl+L` | force a full redraw |
| `Ctrl+C`, `Ctrl+D`, `Esc` | 7.4 |
| `?` (empty composer) | help |

**Reserved:** `Ctrl+G` opens `nocterm`'s DebugOverlay in `runAppImpl` and
must not be bound. Spike S0 checks whether it can be disabled in release
builds. If it can, disable it.

**Stick-to-bottom.** The viewport uses `AutoScrollController(autoScrollThreshold: 1.0)`.

- Any upward scroll, by wheel or `PageUp`, unsticks the viewport.
- New content while unstuck does not move the viewport. It shows
  `↓ N new lines (End)` at the bottom-right of the viewport.
- Reaching the bottom, `End`, `Ctrl+End` or `Esc` re-sticks it.
- Submitting a message always re-sticks.

### 7.6 Mouse and text selection

`nocterm` enables SGR mouse tracking, including all-motion mode 1003, so
plain drag-select goes to the app. The README's "Keys" section documents
the terminal modifiers for native selection:

| Terminal | Modifier |
| --- | --- |
| Most terminals (xterm-compatible) | `Shift`+drag |
| iTerm2 | `Option`+drag |
| Windows Terminal | `Shift`+drag |

The README also documents `--plain` for long copy sessions. Clicking does
nothing in this release (U6).

## 8. Streaming and rendering performance

- Deltas are appended to `AssistantItem.markdown` in the controller. The
  view re-renders through the 16 ms coalescer (4.1). A long answer must not
  re-parse every previous item. Only the streaming item's component
  rebuilds, keyed by ID. `ListView.builder` builds only the visible items.
- `MarkdownText` re-parses the streaming item on each frame. For answers
  over 20,000 characters, the assistant block splits the text at the last
  blank line outside a code fence. The stable prefix renders through a
  cached `MarkdownText`, and only the tail re-parses. A unit test asserts
  that the split never lands inside a fence.
- A `jobProgress` event costs at most one line of `tail` per event. The
  runtime throttles progress. The view never reads stdout files.
- Benchmark B-PERF (a `testNocterm` test, not a gate): streaming 2,000 deltas
  through a scripted client into an 80×24 tester finishes in under 2 s on CI.
  The result is recorded in the PR.

## 9. Plain mode and non-TTY fallback

- Plain mode is the existing REPL, unchanged in output, moved to
  `lib/src/plain/`, and re-hosted on `AgentController`. Every existing test
  under `test/plain/` passes with identical expectations, and so does the
  CI pipe smoke test.
- Front-end selection follows 3.2. Two cases are always plain:
  `printf 'hello\n/exit\n' | harness --model scripted` and
  `harness --model scripted > log.txt`. Because the TUI requires stdout to be
  a terminal, redirected output never contains escape sequences from
  `nocterm`.
- `harness init`, `config path`, `config show`, `providers`, `--help` and
  `--version` never start `nocterm`. `bin/harness.dart` must not import
  `tui/` at the top level in a way that runs code. Importing is fine, because
  `runApp` is only called from `runTui`.
- In TUI mode, nothing writes to stdout or stderr directly while `runApp`
  is active:
  - `Terminal.write` and `writeError` throw `StateError('TUI owns the terminal')`
    in debug builds. The TUI front end never calls them.
  - Startup warnings become `NoticeItem`s.
  - `nocterm` captures `print` and sends it to its logger. Production code
    never calls `print`. The boundary test checks this.

## 10. Cross-platform behavior

### 10.1 Terminals

| Platform | Terminals verified manually (11.6) | Notes |
| --- | --- | --- |
| Linux | GNOME Terminal (VTE), Konsole, kitty, xterm, tmux | Shift+Enter works in kitty and in recent VTE when the kitty protocol is negotiated, otherwise use Ctrl+J. Under tmux, check mouse wheel and `Ctrl+J`. |
| macOS | Terminal.app, iTerm2, kitty | Terminal.app has no kitty protocol, so Shift+Enter acts like Enter; hints say Ctrl+J. iTerm2 sends CSI u only when enabled. |
| Windows | Windows Terminal, conhost (Windows 10+) | `nocterm` reads input through Win32 `ReadConsoleInputW` (its only `dart:ffi` use, confined to `harness_cli`). Ctrl+C arrives as a key event or SIGINT. Both reach `KeyRouter.root` as `Ctrl+C`. `Alt+Enter` is bound to full screen by Windows Terminal, so Ctrl+J is the hint. |

### 10.2 Color and glyphs

- `HarnessTheme` uses only the 16 named `Colors` constants plus
  `FontWeight.bold` and `FontWeight.dim` and `TextStyle(reverse: true)`.
  `NO_COLOR`, `--no-color` or `ui.color: never` select the monochrome theme.
  Meaning is then carried by glyphs, bold, dim and reverse, and never by
  color alone. Tier badges stay distinct because the text differs.
- ASCII mode uses `|/-\` spinners, `+`, `-` and `*` glyphs, `>` for the user
  prompt, and `[ ]` borders where supported. It applies when `ui.ascii: true`,
  when `TERM=linux`, or when `HARNESS_ASCII=1` is set.

### 10.3 Resize

`nocterm` re-lays out on resize and fully redraws. Layout decisions that
depend on width use `LayoutBuilder` constraints and never cached sizes:

- header truncation (5.3)
- overlay width, which is `clamp(width - 4, 40, 100)`
- palette height, which is `min(8, height ~/ 3)`
- the too-small screen (5.7)
- the target summary width

The tester cannot resize a running app, so these rules are pure functions
of `(width, height)`. They are unit-tested at 40, 80 and 200 columns. The
app is also rendered at sizes 40×12, 80×24 and 160×48 with
`testNocterm(size:)`. Live resizing is covered by the PTY smoke test on
Linux and macOS (`stty cols` + SIGWINCH) and by the manual pass on Windows.

### 10.4 Secret redaction and untrusted text

`displayText(String raw, Settings config)` is the only way text reaches a
component. It runs these steps in order:

1. `config.redact(raw)`
2. Normalize `\r\n` to `\n`, and expand tabs to 4 spaces.
3. Remove `[\x00-\x08\x0b-\x1f\x7f-\x9f]` and every `ESC`-introduced
   sequence, as `render.dart` does today.
4. Replace unpaired surrogates with `�`.

It applies to everything the view displays:

- deltas and answers
- tool summaries, diffs and command tails
- question text and option labels
- error messages, file paths and journal-replayed text

Redaction runs on each streaming append. Redacting only the joined text
would let a key split across two deltas through, so the controller keeps
the last `maxSecretLength - 1` characters of the unflushed tail out of the
view until the next delta or the end of the stream.

Composer submissions and question answers are redacted before they go to
`submit` and `answer`, which is existing behavior. History is redacted
before it is written.

A test feeds a scripted model whose output contains the key split across
two deltas, plus an `ESC[2J` sequence. It asserts that the rendered screen
contains `[redacted]`, never the key, and that the screen is not cleared.
This is test Z1.

## 11. Verification

All tests are offline unless they are tagged `live`. Each acceptance
scenario names its test file. **Kind** is `unit` (pure Dart), `tui`
(`testNocterm`), `plain` (existing `TestTerminal`), `proc` (a subprocess via
pipes), `pty` (`tool/pty_smoke.py`) or `live`.

### 11.1 Test support

```dart
// test/support/tui_harness.dart
Future<TuiDriver> startTui(NoctermTester tester, {
  List<String> args = const ['--model', 'scripted'],
  Map<String, String> env = const {},
  ScriptedGate? gate,               // lets a test release deltas one by one
  FakeClock? clock,                 // approval arming, toasts, double Ctrl+C
}) async { ... }                    // builds FakeHost + temp store/workspace,
                                    // pumps HarnessApp(controller, animate: false)

extension on NoctermTester {
  Future<void> pumpUntil(bool Function(String screen) done,
      {Duration timeout = const Duration(seconds: 10)});  // pump(20ms) loop; fails with renderToString()
  Future<void> ctrl(LogicalKey key) => sendKeyEvent(
      KeyboardEvent(logicalKey: key, modifiers: const ModifierKeys(ctrl: true)));
  Future<void> type(String text) => enterText(text);
  String get screen => terminalState.getText();
}
```

- `NoctermTester` methods that are used: `pumpComponent`, `pump`,
  `pumpAndSettle`, `enterText`, `sendKey`, `sendKeyEvent`, `sendEnter`,
  `sendEscape`, `sendTab`, `sendArrowUp` and `sendArrowDown`,
  `sendMouseEvent`, `terminalState` (`getText`, `containsText`,
  `getStyledText`) and `renderToString`.
- Matchers that are used: `containsText`, `containsTextOnce` and
  `hasStyledText`.
- Async runtime work (journal writes, scripted model) runs on real time, so
  tests synchronize through `pumpUntil` and never through fixed sleeps.

### 11.2 Acceptance scenarios

**Workspace and packaging (W)**

| ID | Kind | Scenario |
| --- | --- | --- |
| W1 | unit (root `test/boundary_test.dart`) | Root `pubspec.yaml` `dependencies` keys are exactly `{crypto, path}`. Root `pubspec.lock` has no `nocterm` or `ffi` entry. No file under root `lib/`, `bin/`, `example/` or `test/` contains `package:nocterm`, `package:ffi` or `dart:ffi`. Root `lib/cli/` does not exist. |
| W2 | unit (`harness_cli/test/boundary_test.dart`) | Only files under `lib/src/tui/` import `package:nocterm`. `lib/src/app/` never imports `tui/` or `plain/`. Only `lib/src/app/host.dart` references `stdin`, `stdout`, `stderr`, `ProcessSignal` or `exit(`. No file in `lib/` calls `print(`. |
| W3 | proc | `dart compile exe packages/harness_cli/bin/harness.dart -o <tmp>/harness` succeeds when run from the repository root. `<tmp>/harness --version` prints `harness 0.2.0`. |
| W4 | proc | `dart analyze --fatal-infos` at the root succeeds in a copy where `packages/harness_cli/.dart_tool` does not exist (exclusion honored, 2.3). |
| W5 | proc (CI only) | `dart pub global activate --source path packages/harness_cli`, then `harness --version`. |
| W6 | existing | Root `dart test -x isolation` and `dart test -t isolation` pass. `git diff --stat origin/main -- example/` is empty. |

**Front-end selection and plain fallback (F)**

| ID | Kind | Scenario |
| --- | --- | --- |
| F1 | proc | `printf 'hello\n/exit\n' \| harness --model scripted ...` prints `You said: hello`, and stdout contains no `\x1b[?1049h`. |
| F2 | plain | All moved `test/plain/*` tests pass with assertions unchanged. |
| F3 | unit | Mode selection table 3.2: every combination of `--plain`, input TTY, output TTY, `TERM=dumb` and `ui.mode`. `ui.mode: "tui"` fails config validation. |
| F4 | unit | When the injected `TuiRunner` throws before the first frame, `harness` writes `TUI unavailable (...)` to stderr and runs plain mode. |
| F5 | proc | `harness init --provider anthropic --non-interactive`, `config path`, `config show` and `providers` give output byte-identical to `main` for the same inputs (golden files), from a TTY-less process. |

**Layout and header (T)**

| ID | Kind | Scenario |
| --- | --- | --- |
| T1 | tui | At 80×24 with `--model scripted`, the first frame shows `harness`, the workspace basename, `scripted`, `SAFE`, `new` and `no sandbox` on row 0. The composer placeholder and `Ready` are on the last two rows. |
| T2 | tui | `--tier yolo` renders `YOLO` with `hasStyledText('YOLO', <red reverse bold>)`. `/tier` → SEMI-AUTO → Enter updates the badge on the next frame. |
| T3 | unit + tui | At 40 columns, the header drops fields in the order of 5.3, and `SAFE` stays visible. At 39×10, the too-small message is shown. |
| T4 | tui | After the first message, the header session field changes from `new` to the first 8 characters of the journal's session ID. |
| T5 | tui | `NO_COLOR=1`: `getStyledText()` has no foreground colors, and the badges and glyphs are still present. |

**Conversation and streaming (S)**

| ID | Kind | Scenario |
| --- | --- | --- |
| S1 | tui | `stream 5` with a gate. After releasing 2 deltas, the screen shows `chunk 1 chunk 2` and the spinner state `Running`. After the rest, it shows `Ready`, and the usage line appears below the answer. |
| S2 | tui | A scripted answer with `# Title`, a list, `` `code` `` and a fenced block renders headings, bullets and a code block (no literal ```` ``` ```` on screen). A half-streamed fence renders as code. |
| S3 | unit | `Conversation.replay(journal)` equals the live conversation after edit, run, ask and stream turns (by item type, text, tool status, diff and exit code). |
| S4 | tui | `--resume` shows the previous turn's user and assistant blocks and tool cards before any new input. |
| S5 | tui | Scrolling: after 200 lines of output, `PageUp` shows `↓ N new lines` while new deltas arrive and the viewport does not move. `End` re-sticks it. Wheel-up via `sendMouseEvent` also unsticks. |
| S6 | tui | `fail` model then retry: the discarded partial renders dim with `partial response discarded; retrying`, and the final answer renders normally. |

**Tool cards (K)**

| ID | Kind | Scenario |
| --- | --- | --- |
| K1 | tui | `read note.txt` → a `✓ read_file  note.txt` card with a line count. |
| K2 | tui | `--tier semi_auto`, `edit note.txt draft ready` → the card shows `edit_file note.txt · +1 −1` and a DiffBox with a green `+Status: ready` and a red `-Status: draft`. The file changes on disk. |
| K3 | tui | `--tier yolo`, `run <dart> <script printing 3 lines slowly>` → during the run, the card shows a spinner, `pid N`, a rising elapsed time and the tail lines. After the run, `exit 0 · Ns` is green. A non-zero exit shows red `exit 3`. |
| K4 | tui | A diff over `ui.diffPreviewLines` shows `… N more lines · Ctrl+O to expand`. `Ctrl+O` shows every line, and a second `Ctrl+O` collapses them. |

**Approvals (A)**

| ID | Kind | Scenario |
| --- | --- | --- |
| A1 | tui | Tier `safe`, `edit note.txt draft ready` → ApprovalOverlay with `Approval required`, `edit_file`, `note.txt`, the diff, `[y] Yes, once`, `[s]`, `[a]` and `[n]`. No `{` or `"resource"` appears on screen. `y` → the file is changed, and the journal's `approvalDecided.decision` is `once`. |
| A2 | tui | Arming: with `approvalArmMs: 400` and a fake clock, `y` sent at +100 ms does nothing, and `y` at +450 ms approves. Text typed in the composer just before the overlay opened is neither applied as a decision nor lost from the composer. |
| A3 | tui | `Esc` → denied. The card shows `⊘ denied`, the file is unchanged, and the turn completes. |
| A4 | tui | `a` → a workspace rule is saved. `/rules` lists it with the scope `workspace`. A restart (new tester, same store) edits the same path with no overlay. |
| A5 | tui | Run in `safe` with an unbounded command → `[a]` is absent, and pressing `a` does nothing. |
| A6 | tui | `Ctrl+C` in the approval overlay denies and cancels the turn: `Turn cancelled.`, and the composer is usable. |
| A7 | tui | `d` toggles the full diff. Arrow keys scroll it, and `d` returns to the option list. |

**Questions and pauses (Q, B)**

| ID | Kind | Scenario |
| --- | --- | --- |
| Q1 | tui | `ask Pick one\|red,blue` → QuestionOverlay with `1. red`, `2. blue` and `3. Decline to answer`. `Down`, `Enter` → `You chose blue`. |
| Q2 | tui | `ask What is your name?` → a text field. Typing `Ada` + `Enter` → `Hello, Ada`. |
| Q3 | tui | `Esc` → the status bar shows `Paused: waiting for your answer`. `Enter` on an empty composer reopens the overlay. Answering resumes the turn. |
| B1 | tui | A profile with `limits.turnTokens: 50` and `stream 200` → PauseOverlay `token budget reached` with tokens used. `Enter` with the default amount resumes, and the answer completes. |
| B2 | tui | Cost budget with prices → `[c] Add budget`. An invalid amount `abc` shows an inline error, and the overlay stays open. |
| B3 | tui | `x` → `Turn cancelled.`. `Esc` → `Paused: token budget reached` in the status bar, and a restart with `--resume` reopens the overlay. |

**Palette and pickers (P)**

| ID | Kind | Scenario |
| --- | --- | --- |
| P1 | tui | Typing `/` shows every non-hidden command. `/mo` filters to `/model`. `/modle` suggests `/model` (distance). `Tab` completes it to `/model `. |
| P2 | tui | `/model` + `Enter` opens ModelPicker with profiles from config, `●` on the active entry, and `✗ not set` dim on a profile whose key variable is unset. That row cannot be chosen. Choosing another profile updates the header and adds a NoticeLine. The next turn's `configSnapshot.model.profile` is the new profile. |
| P3 | tui | `/tier` → choosing `YOLO` asks for confirmation. `n` keeps the old tier, and `y` sets it. |
| P4 | tui | `/rules` with one rule and one grant renders a two-row table. `r`, then `y`, revokes the rule, and a reopened overlay shows one row. During a running gated turn, `r` shows `available when the agent is idle`. |
| P5 | tui | `/sessions` with three prior sessions lists them sorted with turns and status. Typing a filter narrows the list. `Enter` resumes the session, replays its blocks, and the header ID changes. |
| P6 | tui | `/status`, `/config` and `/compact` add InfoCards with labeled rows and no JSON braces. `/config` never shows a key value. |
| P7 | tui | `/help` and `?` show commands and keys. `Esc` closes help. |
| P8 | tui | `/new` clears the viewport and shows `new` in the header. `/exit` leaves the app with code 0 and prints the summary line. |
| P9 | tui | Prompt history: send `one` and `two`, then `Up`, `Up` shows `one` and `Down` shows `two`. A multi-line draft is not replaced by `Up` on a non-first line. History survives a restart and is redacted. |

**Cancel and exit (X)**

| ID | Kind | Scenario |
| --- | --- | --- |
| X1 | tui | Gated `stream 1000`, `Ctrl+C` → `Cancelling…`, then `Turn cancelled.`. The journal has `cancelRequested` and `runFinished(status: cancelled)`, and a next message `hello` completes. |
| X2 | tui | Idle with an empty composer: `Ctrl+C` shows the toast. A second press within 2 s exits with 0. After 2 s (fake clock), a press shows the toast again and does not exit. |
| X3 | tui | Idle with text: `Ctrl+C` clears the composer and does not exit. |
| X4 | tui | `Ctrl+D` on an empty composer exits with 0. |
| X5 | pty | During `run sleep 30` (POSIX, tier yolo), Ctrl+C cancels, and no `sleep` process survives. Pressing Ctrl+C twice during a stuck cancel exits with 130, and the session journal reopens with `--resume`. |
| X6 | pty | After every exit path, the byte stream ends with the leave-alternate-screen and show-cursor sequences, and the summary line is printed after them. |
| X7 | tui | Queued follow-up: type `two` + `Enter` during a gated turn. The screen shows `queued`. When the turn completes, `two` is submitted automatically. After a cancel, `two` returns to the composer. |

**Platform, resize and secrets (R, Z)**

| ID | Kind | Scenario |
| --- | --- | --- |
| R1 | tui | The same scripted session renders at 40×12, 80×24 and 160×48 with no exceptions. The overlay width obeys `clamp`. |
| R2 | pty | Linux and macOS: changing `cols` from 80 to 50 and sending SIGWINCH changes the header layout. The process survives, and `Ctrl+D` exits with 0. |
| R3 | unit | Keymap: `Ctrl+J`, `Shift+Enter` and `Alt+Enter` insert a newline. A trailing `\` + `Enter` inserts a newline. `Enter` submits. |
| Z1 | tui | Secret split across deltas plus `ESC[2J` (10.4): `[redacted]` is shown, the key is never in any `renderToString()` frame, and the screen is not cleared. |
| Z2 | tui | A key in a tool error, a file path, a question and a `/config` value: none appears in any frame, and none appears in the history file. |
| Z3 | unit | `displayText` strips C0 and C1 controls and ESC sequences, and keeps `\n` and Unicode. |

### 11.3 PTY smoke (`tool/pty_smoke.py`)

The driver is Python 3 standard library only (`pty`, `os`, `select`,
`termios`, `fcntl`, `signal`, `struct`). It runs on Linux and macOS CI
runners. Usage:

```sh
python3 tool/pty_smoke.py <path-to-compiled-harness> <scenario>
```

| Scenario | Steps |
| --- | --- |
| `basic` | Start `--model scripted` in an 80×24 PTY. Wait for `SAFE`. Send `hello\r` and wait for `You said: hello`. Send `/exit\r`. Expect exit code 0, the alternate screen left, and the summary line. |
| `cancel` | `--tier yolo`. Send `run sleep 30\r`, wait for `pid`, send `\x03`, wait for `Turn cancelled.`. Check that no `sleep` child survives (`ps`). Send `\x04`, expect exit code 0. |
| `force` | `stream 100000 slow`. Send `\x03` twice quickly. Expect exit code 130 and the terminal restored. |
| `resize` | R2 |
| `restore` | X6 |

The driver strips escape sequences before matching. Strings are matched as
short whole tokens, because a diff renderer can split long strings.

The test `test/process/pty_test.dart` is tagged `pty` and skipped on
Windows. It compiles the executable once and shells out to the driver.

### 11.4 Live verification (`test/live_tui_test.dart`, tagged `live`)

For each provider whose key variable is set (the same matrix as
`test/plain/live_repl_test.dart`), the test runs in-process with the real
`ClientFactory`, tier `semi_auto`, at size 120×40, and uses a temporary
workspace with `note.txt` (`Status: draft`):

1. `Change the status in note.txt from draft to ready, then show the new
   file in a fenced code block.` Assert:
   - at least two frames with growing assistant text before `Ready`
   - an `edit_file` card with a DiffBox containing `+Status: ready`
   - a code block rendered without literal fences
   - `note.txt` reads `Status: ready`
   - the usage line reports tokens
2. `Run "dart --version" and report the result.` Assert that the
   ApprovalOverlay shows `run_command` and `$ dart --version`, press `y`,
   then assert the card shows `exit 0` and the answer contains `Dart`.
3. `Ask me which color I prefer using the ask_user tool with options red and
   blue.` Assert the QuestionOverlay, choose `blue`, and assert the answer
   mentions blue.
4. `Count slowly from 1 to 300, one number per line.` Send `Ctrl+C` after the
   first delta. Assert `Turn cancelled.`, then that `hello` completes.
5. `/model` → choose the scripted entry (always enabled) → `hello` → assert
   `You said: hello`. This switches mid-session without restarting.

Record each run in the PR description as `provider, model, endpoint kind,
date, pass/fail`.

There is also a manual live run on one real terminal per OS: steps 1 to 4
plus `/sessions` resume, `/rules` revoke, a budget pause (profile
`limits.turnTokens: 2000`), and a resize. Record a short asciinema or
screenshot set in the PR.

### 11.5 CI plan (`.github/workflows/dart.yml`)

```yaml
name: Dart milestone
on: [push, pull_request]
permissions:
  contents: read
jobs:
  verify:
    strategy:
      matrix:
        os: [ubuntu-latest, macos-latest, windows-latest]
    runs-on: ${{ matrix.os }}
    steps:
      - uses: actions/checkout@v4
      - uses: dart-lang/setup-dart@v1
        with:
          sdk: 3.14.2
      - run: dart pub get --enforce-lockfile
      - run: dart pub get --enforce-lockfile
        working-directory: packages/harness_cli
      - run: dart format --output=none --set-exit-if-changed .          # both packages
      - run: dart analyze --fatal-infos                                 # root (excludes packages/)
      - run: dart analyze --fatal-infos
        working-directory: packages/harness_cli
      - run: dart test -x isolation                                     # root core suite + W1
      - run: dart test -x live,pty
        working-directory: packages/harness_cli
      - name: Compile and smoke-test harness
        shell: bash
        run: |
          set -eu
          out="$(mktemp -d)"; mkdir "$out/work"
          exe="$out/harness"; if [ "$RUNNER_OS" = Windows ]; then exe="$exe.exe"; fi
          dart compile exe packages/harness_cli/bin/harness.dart -o "$exe"
          "$exe" --version | grep -F 'harness 0.2.0'
          printf 'hello\n/exit\n' | "$exe" --config "$out/config.json" --store "$out/store" \
            --workspace "$out/work" --model scripted > "$out/transcript"
          grep -F 'You said: hello' "$out/transcript"
          if grep -qF "$(printf '\033[?1049h')" "$out/transcript"; then exit 1; fi   # F1: no TUI on a pipe
          echo "HARNESS_EXE=$exe" >> "$GITHUB_ENV"
      - name: PTY smoke
        if: runner.os != 'Windows'
        shell: bash
        run: for s in basic cancel force resize restore; do python3 tool/pty_smoke.py "$HARNESS_EXE" "$s"; done
      - name: Global activate (W5)
        shell: bash
        run: |
          set -eu
          dart pub global activate --source path packages/harness_cli
          if [ "$RUNNER_OS" = Windows ]; then
            "$LOCALAPPDATA/Pub/Cache/bin/harness.bat" --version | grep -F 'harness 0.2.0'
          else
            "$HOME/.pub-cache/bin/harness" --version | grep -F 'harness 0.2.0'
          fi
  isolation:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: dart-lang/setup-dart@v1
        with:
          sdk: 3.14.2
      - run: dart pub get --enforce-lockfile
      - run: dart pub get --enforce-lockfile
        working-directory: packages/harness_cli
      - run: dart test -t isolation
```

The global activate step calls the pub cache's `bin` shim directly, so it
does not depend on `PATH`. If the Windows shim path differs on the runner,
the implementer fixes it in this step and nowhere else. The isolation job
pre-fetches both lockfiles so that the offline `pub get` in the copied tree
succeeds.

### 11.6 Manual platform pass (before merge)

Use `--model scripted`, and one live provider where available, in each
terminal from 10.1. Check:

- layout and colors
- `NO_COLOR`
- Ctrl+J and Shift+Enter
- paste of 50 lines
- mouse wheel scrolling
- Shift+drag selection
- Ctrl+C at idle, while running, and twice while cancelling
- the approval overlay keys
- resize while streaming
- `run ping -n 30 127.0.0.1` cancelled on Windows with no `ping` left (Task Manager)
- non-ASCII input (type the code points U+0068 U+00E9 U+006C U+006C U+006F U+0020 U+4F60 U+597D in sequence)
- terminal state after exit (cursor visible, no mouse escape garbage when
  clicking afterwards)

Record the results in the PR as a table of terminal × check.

## 12. Runtime surface used

No core change is required. The controller uses the same public APIs listed
in `docs/interactive-cli.md` section 12: `DurableSession.submit`,
`.answer`, `.cancelPaused`, `.revokeGrant`, `.inspectContext` and
`.reconcile`, `SessionStore`, `Transcript.fold`, `Session.history`,
`RuleStore`, `sessionGrants`, `questions`, `InputInbox.queued`,
`isolation` and `isolationWarning`, `Cancellation`, and the provider
adapters.

Replay needs `modelResponded.text` and `.content` and `runStarted.message`,
which journals already record. If implementation finds a missing hook, add
it under U7 and list it in the PR.

## 13. Build order

Each step starts with its failing test.

0. **Spike S0** (time-boxed to half a day; findings go in the PR
   description). Using `nocterm` 0.9.0 from the lockfile, confirm the
   following and adjust the named sections if needed:
   - whether `backend.requestExit` calls `exit()` (7.4)
   - whether `runApp` starts a log or WebSocket server by default and on
     which interface. If it listens on anything other than loopback, or
     can't be disabled, report it before continuing.
   - whether the `Ctrl+G` DebugOverlay can be disabled (7.5)
   - that `enableHotReload: false` prevents any VM-service requirement in
     AOT builds
   - that `sendMouseEvent` with wheel buttons scrolls `ListView` in the
     tester (S5)
   - that `Ctrl+J` arrives as Enter+ctrl or LF on Windows console input
1. **G0 migration** (2.4), with no behavior change. Both packages are green,
   and W1, W2, W4 and W6 pass.
2. `app/format.dart` (`displayText`, `targetSummary`), `app/diff.dart` and
   `app/history.dart`, with unit tests (Z3, R3 logic, P9 storage).
3. `app/conversation.dart` reducer and replay (S3).
4. `AgentController`. Port `Repl` logic into it. Plain front end on top. All
   F2 plain tests stay green at every commit.
5. Front-end selection and `--plain` (F1, F3, F4, F5).
6. `tui/` skeleton: `runTui`, `HarnessApp`, header, viewport, composer,
   status bar (T1 to T5, S1, S2, S4).
7. Tool cards and diff box (K1 to K4, S6). Streaming performance (8).
8. Overlays: approval (A1 to A7), question (Q1 to Q3), pause (B1 to B3).
9. Palette and pickers (P1 to P9).
10. Keys, focus, Ctrl+C and exit (X1 to X4, X7). Scrolling (S5). Resize (R1).
    Secrets (Z1, Z2).
11. PTY driver and process tests (X5, X6, R2, W3). CI workflow (11.5).
    `packages/harness_cli/README.md`.
12. Live test (11.4), manual platform pass (11.6), PR.

## 14. Out of scope (this release)

- Mid-turn steering from the TUI. A queued follow-up is supported (7.3).
  Steering stays in `example/harness.dart send --steer`.
- Mouse clicking and selecting cards, and copying to the clipboard (OSC 52).
- Themes beyond the default and monochrome themes.
- Inline image rendering.
- Session-level budgets.
- Multi-agent views.
- OS sandboxing. The header only reports its absence.
- Publishing `harness_cli` to pub.dev (`publish_to: none`).

## 15. Handoff summary (for the implementation engineer)

- **What to build:**
  - Move `lib/cli/*`, `bin/harness.dart` and `test/cli/*` into
    `packages/harness_cli` (path dependency on the root). The root keeps
    only `crypto` and `path`, and loses `executables`.
  - Add a frontend-neutral `AgentController` and a pure `Conversation`
    reducer under `lib/src/app/`.
  - Re-host the existing plain REPL on the controller with byte-identical
    output.
  - Build the `nocterm` TUI under `lib/src/tui/` (sections 5 to 7).
  - Update the adapter isolation test, CI, and the READMEs.
- **Start here:** spike S0, then G0 (the migration must be green before any
  new code), then follow section 13.
- **Key decisions:**
  - Path dependency instead of a pub workspace (2.1).
  - The TUI starts only when stdin and stdout are both TTYs and `--plain` is
    absent. Otherwise plain mode runs, and a TUI that fails before its first
    frame falls back to plain mode (3.2).
  - Overlays live in a `Stack` owned by `HarnessApp`, and focus is a pure
    function of state (5.2, 7.1).
  - Approval overlays arm after 400 ms, and every ambiguous exit denies
    (6.2).
  - Ctrl+C is consumed as a key event by `KeyRouter.root`:
    - running: cancel
    - cancelling: force-quit with 130
    - idle with text: clear
    - idle with an empty composer: press twice to exit
    - in overlays: the overlay's own rule from 7.4
  - The viewport is a journal projection rebuilt on resume (U2).
  - One `displayText()` path performs redaction and control stripping,
    including keys split across deltas (10.4).
- **nocterm facts verified from 0.9.0 sources** (re-check in S0):
  - `runApp(Component, {enableHotReload, backend})`. Pass
    `enableHotReload: false`.
  - `shutdownApp([code])` restores the terminal (alternate screen, mouse,
    kitty keyboard, raw mode).
  - `TextField(maxLines: 1)` is the default. Plain Enter calls
    `onSubmitted`. With `maxLines != 1`, Shift, Ctrl or Alt+Enter and Ctrl+J
    insert a newline.
  - `ListView.builder` and `AutoScrollController` exist. `ScrollController`
    has no `animateTo`.
  - `MarkdownText(data, {styleSheet})` handles GitHub-flavored Markdown.
    Ordered-list numbering is not implemented.
  - `TextStyle` has `color`, `backgroundColor`, `fontWeight` (`bold`,
    `dim`), `fontStyle`, `decoration` and `reverse`.
  - `print` is captured to `nocterm`'s logger.
  - `dart:ffi` is used only by `nocterm`'s Win32 input backend.
  - The tester API is listed in 11.1. The tester cannot resize.
- **Traps:**
  - Never write to stdout while `runApp` is active.
  - `Ctrl+G` is `nocterm`'s debug overlay.
  - Fast typing can arrive as a paste batch, so never treat paste as
    submit.
  - `nocterm` all-motion mouse tracking blocks plain drag-select. Document
    Shift+drag.
  - Spinners must be disabled (`animate: false`) or `pumpAndSettle` never
    settles.
  - `runApp` returns up to about 1 s after shutdown.
  - The adapter isolation test must filter markers in the moved
    `providers.dart` and run `pub get --offline` in the sub-package.
  - Never hold a `SessionWriter` between turns, and enforce U3 for
    commands that write.
- **Done means:**
  - Every scenario in 11.2 passes.
  - CI (11.5) is green on Linux, macOS and Windows for both packages.
  - Live results for at least one provider are recorded.
  - The manual platform pass (11.6) is recorded in the PR.
  - `example/` is unchanged.
