# Drive Harness over ACP v1

Configure a model with `harness init`, then set your ACP client's agent command to
`harness` with `["acp"]` as its arguments. Use an absolute executable path if the
client starts with a different PATH. For example, an offline test client can run:

```sh
harness acp --model scripted:test --store /absolute/path/to/store
```

Harness reads and writes UTF-8 JSON-RPC 2.0, one message per line. Standard error
carries diagnostics. The server runs in the spawned process and uses the same
session store as the terminal CLI. To open an ACP session in the terminal, run
`harness --workspace DIR --store DIR --resume ID` with the same workspace and
store, or open the session picker with `harness --resume`.

1. Send `initialize` with `{"protocolVersion":1}`.
2. Send `session/new` with an absolute workspace `cwd` and `"mcpServers":[]`, or
   send `session/load` with the same fields and a durable `sessionId`. Load
   replays history before returning. `session/list` discovers saved sessions
   and accepts a workspace filter.
3. Send `session/prompt` with the session ID and an array of content blocks.
   Harness accepts text, PNG/JPEG/GIF/WebP images, resource links and embedded
   resources. Images are limited to 5 MiB each and 20 MiB per prompt.
4. While the turn runs, keep reading `session/update` notifications and answer
   `session/request_permission` using its request ID. “Always allow” appears
   only when Harness can save a workspace rule for the specific tool and scope.
   Send a `session/cancel` notification to cancel the turn or a pending approval.
5. Use `session/set_mode` or `session/set_config_option` between prompts to
   change the active permission mode or model. `session/close` releases the
   active session. Closing stdin shuts down the process and cancels active turns.

Use `harness acp --help` for startup flags. `--workspace` sets the default
workspace filter for listing. New and loaded sessions still require an explicit
`cwd`. Use `--config`, `--profile` or `--model` to choose the configuration
and model. Normal Harness sandbox and permission settings apply.

Configure and trust MCP servers through Harness. ACP accepts MCP server lists
from clients during session setup and writes a diagnostic to standard error
when it ignores supplied servers. Only trusted MCP servers configured in Harness
are available. See the [local capability guide](local-capabilities.md).
