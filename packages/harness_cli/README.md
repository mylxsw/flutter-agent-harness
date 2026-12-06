# Harness terminal agent

From the repository root, run `dart pub global activate --source path packages/harness_cli`. Add the pub cache bin directory to your PATH.

## First run

Run `harness` in your project. With no model configured it starts with setup, in two choices:

1. **A connection.** Built-in OpenAI, Anthropic and Gemini connections whose key variable (`OPENAI_API_KEY`, …) is set are listed first; Enter takes the first. "Custom gateway" asks for a base URL and guesses the protocol (OpenAI Chat, OpenAI Responses, Anthropic or Gemini), a name and a key variable from it. "Local model" adds Ollama at `http://localhost:11434/v1`, which needs no key.
2. **A model,** from the list harness fetches from that connection. Type a number, words to search (`son55` finds `claude-sonnet-5-5`), or a full ID that is not listed.

The first model chosen becomes the default. Only the key variable's name is saved, never the key. To look around without a key, run `harness --model scripted`: a clearly marked demo that walks through reading code, approvals, failures and interrupts with staged data. It calls no model and changes no files. (`scripted:test` is the instruction-driven model used by the test suite.)

### Model lists

A model is named `connection/model`, such as `anthropic/claude-sonnet-5-5` or `openrouter/qwen/qwen3-coder`. Lists are cached in the store (`models-cache.json`) and refreshed when older than a day. Context windows and prices are shown only when the endpoint reports them (OpenRouter, vLLM and Gemini do; OpenAI and Anthropic list IDs only), and `—` otherwise.

When a list cannot be fetched, harness says why and what to do:

| Result | What happens |
| --- | --- |
| No list endpoint (404/405, not JSON) | Type model IDs; the connection stops asking for a list |
| 401 | The key variable is named so you can fix it or name another |
| 403 | Either the key may not list models or it is the wrong key: type IDs or name another variable |
| Offline, 429, 5xx | The cached list is used, marked with its age; Ctrl+R retries |
| Empty list | Typed IDs; for Ollama, a hint to `ollama pull` first |

Typed IDs can be checked with one short request each. That is billed, so it only happens when you choose **Check**; the default is **Skip**. Redirects are never followed, so a key only goes to its own connection's URL.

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

- `/model`: favorites, then every connection's models in one searchable list. Enter switches, Tab makes the highlighted model the default, Ctrl+F adds or removes a favorite, Ctrl+R refreshes the lists and → edits the model's context window, output limit, prices or alias. A search that matches nothing offers the text as a custom ID. `/model WORDS` switches at once when one model matches.
- Ctrl+P switches to the next favorite.
- `/connect` adds a gateway or local endpoint; `/provider NAME` switches to a connection.
- `/tier`, `/rules` (review or revoke saved permissions), `/new`, `/compact` and `/status`.
- `/resume` and `/sessions`.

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

`harness init --non-interactive --provider … --model … [--name ALIAS]` still works as before; `--name` creates an alias.

### Configuration file

Schema 2 keeps connections, per-model settings, aliases and favorites apart:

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
  "models": {"corp/qwen3-coder-plus": {"contextWindow": 131072}},
  "aliases": {"work": {"model": "corp/qwen3-coder-plus", "tier": "semi_auto"}}
}
```

A schema 1 file (`profiles`, `defaultProfile`) is read as it is: each profile becomes an alias of the same name, so `--profile NAME` and `/model NAME` keep working, and profiles sharing an endpoint and key variable share a connection. The file is rewritten in schema 2 only when harness next saves a change, and the original is kept beside it as `config.v1.json`.

## Language

The interface is English or Chinese. It follows `ui.language` in the config (`auto`, `en` or `zh`), then `HARNESS_LANG`, then a `zh` locale in `LANG`/`LC_*`. Some CJK fonts draw ambiguous-width symbols (●, ·, ⇧) double-width, which can shift columns. A font such as DejaVu Sans Mono or one that treats them as single-width avoids that.
