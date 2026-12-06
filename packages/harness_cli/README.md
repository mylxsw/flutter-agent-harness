# Harness terminal agent

From the repository root, run `dart pub global activate --source path packages/harness_cli`. Add the pub cache bin directory to your PATH.

## First run

Run `harness` in your project. With no model configured the full-screen UI opens on the welcome card with setup, in two choices. Esc leaves without saving anything; without a locale, `L` switches between English and Chinese.

1. **A connection.** Connections with a key are listed first: built-in OpenAI, Anthropic and Gemini whose key variable (`OPENAI_API_KEY`, …) is set, and OpenRouter or DeepSeek when `OPENROUTER_API_KEY` or `DEEPSEEK_API_KEY` is. Enter takes the first. "Local model" points at Ollama (`localhost:11434`) or LM Studio (`localhost:1234`), whichever answered a 200 ms probe, and needs no key. "Custom gateway" asks for a base URL and guesses the protocol (OpenAI Chat, OpenAI Responses, Anthropic or Gemini), a name and a key variable from it.
2. **A model,** from the list harness fetches from that connection. Type words to search (`son55` finds `claude-sonnet-5-5`), or a full ID that is not listed. Esc goes back to the connections.

The first model chosen becomes the default, and other connections with a key are listed in the background so their models can be searched too. Only the key variable's name is saved, never the key. `harness init` runs the same setup as numbered prompts, and so does a terminal without the full-screen UI. To look around without a key, run `harness --model scripted`: a clearly marked demo that walks through reading code, approvals, failures and interrupts with staged data. It calls no model and changes no files. (`scripted:test` is the instruction-driven model used by the test suite.)

### Model lists

A model is named `connection/model`, such as `anthropic/claude-sonnet-5-5` or `openrouter/qwen/qwen3-coder`. Lists are cached in the store (`models-cache.json`) and refreshed when older than a day. Context windows and prices are shown only when the endpoint reports them (OpenRouter, vLLM and Gemini do; OpenAI and Anthropic list IDs only), and `—` otherwise.

When a list cannot be fetched, harness says why and what to do:

| Result | What happens |
| --- | --- |
| No list endpoint (404/405, not JSON) | Type model IDs; the connection stops asking for a list. Ctrl+T (or typing `:protocol`) tries another protocol first |
| 401 (Gemini: 400) | The key variable and its last four characters are named; name another variable, or go back to the address and protocol. A new connection whose key is rejected is not saved |
| 403 | Either the key may not list models or it is the wrong key: type IDs or name another variable |
| Offline, 429, 5xx | The cached list is used, marked with its age; Ctrl+R retries |
| Empty list | Typed IDs; for Ollama, a hint to `ollama pull` first |
| Azure OpenAI (`*.openai.azure.com`) | Not probed: deployments are typed. Its `api-key` header is not supported yet |

Typed IDs can be checked with one short request each (at most 16 output tokens, with one tool definition so a model without tool calls is caught). That is billed, so it only happens when you choose **Check**; the default is **Skip**. A failed ID can be edited, removed or kept. If only streaming fails, streaming is turned off for that connection. Redirects are never followed, so a key only goes to its own connection's URL. For a local server, Ollama's `/api/show` supplies context lengths.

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

- `/model`: favorites, then every connection's models in one searchable list: the current connection first, then official services, gateways and local servers. Lists over 20 models fold until searched, and models released over a year ago fold under one row. Enter switches, Tab makes the highlighted model the default, Ctrl+F adds or removes a favorite, Ctrl+R refreshes the lists and → edits the model's context window, output limit, prices, alias, streaming, instructions file or its connection; → on a connection's title row opens that connection's address, protocol and key variable. A model whose check answered shows *verified* and a hand-added one that was never checked *unchecked*; the mark is kept per connection and model, and changing the connection's address, protocol, key variable or streaming clears it. A search that matches nothing offers the text as a custom ID on the current connection, or "on another connection…" to choose one; Enter also adds it to the favorites, Ctrl+Enter uses it once. `/model WORDS` switches at once when one model matches and opens the list when several do.
- Ctrl+P switches to the next favorite and Shift+Ctrl+P to the previous one (where the terminal reports Shift); the status bar shows which.
- `/connect` adds a gateway or local endpoint, then lets you check its models into the favorites (Space checks, Enter keeps them, Esc skips). The full upstream list is cached, but models the endpoint marks as taking no tool definitions, and embedding, speech or image models, are filtered out by default: the **Show all** row at the end of the list (or Ctrl+H, where the terminal reports it apart from Backspace) brings them in and folds them away again. In line mode, type `all`. `/provider NAME` opens `/model` at that connection.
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

A schema 1 file (`profiles`, `defaultProfile`) is upgraded the first time a session starts, with a one-line notice; the original is kept beside it as `config.v1.json`. Each profile becomes an alias of the same name, so `--profile NAME` and `/model NAME` keep working, and profiles sharing an endpoint and key variable share a connection. A tier every profile shares moves to `policy.defaultTier`; profiles with different tiers keep their own, so no model gains permissions. `protocol` also accepts `openai-chat` for `openai`.

## Language

The interface is English or Chinese. It follows `ui.language` in the config (`auto`, `en` or `zh`), then `HARNESS_LANG`, then a `zh` locale in `LANG`/`LC_*`. Some CJK fonts draw ambiguous-width symbols (●, ·, ⇧) double-width, which can shift columns. A font such as DejaVu Sans Mono or one that treats them as single-width avoids that.
