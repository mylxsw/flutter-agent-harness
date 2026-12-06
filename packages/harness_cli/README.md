# Harness terminal agent

From the repository root, run `dart pub global activate --source path packages/harness_cli`. Add the pub cache bin directory to your PATH.

## First run

Run `harness` in your project. If no model is configured yet, it offers to run `harness init`. The wizard asks for the interface language, then a provider, model and the name of the environment variable that holds your key. Only the variable name is saved, never the key. To look around without a key, run `harness --model scripted`: a clearly marked demo that walks through reading code, approvals, failures and interrupts with staged data. It calls no model and changes no files. (`scripted:test` is the instruction-driven model used by the test suite.)

On start, a welcome card shows the workspace, git state, model, permission tier, and whether `AGENTS.md` or `CLAUDE.md` was loaded as project instructions. It also lists recent sessions in this directory.

## Working

Type a task in plain language and press Enter. Each tool call appears as one row. Only failures show a few lines of output, and Ctrl+O expands all output and diffs. File edits and commands that need permission appear inline with a numbered diff:

- `1` allows once
- `2` allows for the rest of the session, when offered
- `3` denies and lets you tell the model what to do instead
- `e` opens the proposed change in `$VISUAL`/`$EDITOR` to read it in full

These keys mean the same thing in every panel, and a number that is not offered does nothing. The panel never creates a workspace-wide rule. Esc also denies. Approval keys are ignored for a moment after the panel appears, so type-ahead cannot answer it.

While a turn runs, keep typing. Your message is queued and sent when the turn ends. ↑ edits it, and Ctrl+U withdraws it. Esc (or Ctrl+C) interrupts the turn, keeps completed steps, and puts a queued message back in the composer.

| Key | Action |
| --- | --- |
| Enter / `\` then Enter | send / new line |
| `/` | command palette (Tab completes) |
| `@` | reference a workspace file |
| `!cmd` | run a shell command; its output goes with your next message |
| `?` | key reference |
| Shift+Tab | cycle permission tier: safe → semi → yolo (yolo asks first) |
| Ctrl+O | expand tool output and diffs |
| Ctrl+R | search input history |
| Page Up / Page Down | scroll |
| Ctrl+C twice, `/exit` | quit (the session is saved) |

Commands include:

- `/model`, which switches profiles; Tab in its picker makes one the default.
- `/tier`, `/rules` (review or revoke saved permissions), `/new`, `/compact` and `/status`.
- `/resume` and `/sessions`.

Run `harness -c` to continue the latest session in this directory, or `harness --resume` to pick one with a preview. Use `harness providers`, `harness config path` and `harness config show` to inspect setup.

## Language

The interface is English or Chinese. It follows `ui.language` in the config (`auto`, `en` or `zh`), then `HARNESS_LANG`, then a `zh` locale in `LANG`/`LC_*`. Some CJK fonts draw ambiguous-width symbols (●, ·, ⇧) double-width, which can shift columns. A font such as DejaVu Sans Mono or one that treats them as single-width avoids that.
