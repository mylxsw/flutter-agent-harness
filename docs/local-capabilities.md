# Local capabilities in Harness

Ask the agent to list its capabilities. The catalog includes built-in tools,
headers from configured Skills, and configured MCP source IDs. Catalog discovery
does not start any server or return Skill instructions.

Configure sources in your private Harness settings file outside the workspace.
The key under `capabilities` is the workspace's canonical absolute path. A Skill
entry selects a workspace-relative directory containing `SKILL.md`. An MCP
entry selects an executable on the host's PATH or a workspace-relative
executable. Choose source names from lowercase letters, digits, hyphens and
underscores, starting with a letter or digit.

```json
{
  "schemaVersion": 2,
  "capabilities": {
    "/absolute/path/to/workspace": {
      "skills": { "review": ".agents/skills/review" },
      "mcp": {
        "notes": {
          "executable": "notes-server",
          "args": ["--stdio"],
          "cwd": ".",
          "passEnv": ["APP_ENV"],
          "secretEnv": ["NOTES_API_TOKEN"]
        }
      }
    }
  }
}
```

Put credential values in the local environment. `passEnv` names the variables a
particular server receives as ordinary settings. Use `secretEnv` for credentials
regardless of length. Credential-named entries in `passEnv` are also treated
as sensitive. Harness masks credentials in textual results and rejects catalog
data that exposes a credential in a schema key or enum. Keep secrets out of command arguments and Skill
files. MCP stderr and raw RPC errors are omitted from results and journals.

The Skill header starts and ends with `---` and contains a `name` matching its
configured source and a single-line `description`. Activation loads the
bounded local file as untrusted guidance. Any tool action suggested by the
Skill runs through the normal dispatcher with its own policy decision.

`mcp_discover` shows the executable, arguments and working directory before it
starts an approved stdio process. It returns qualified IDs, input schemas and
revision tokens. `mcp_invoke` uses one ID, its revision token and an argument
object. The invocation approval covers starting a fresh process and making that
call. Both CLI approval prompts show a bounded preview of the pending arguments.
The preview labels sensitive values as `[redacted]` and fields cut by display
limits as `[omitted]`. The durable journal masks recognizable credential
arguments in approval, replay and compaction evidence. If a resumed call needs an argument
that was masked, make a fresh request through the normal approval flow.

Harness checks the live descriptor and launch identity before sending any tool
request. Removing a source or changing its allowed environment invalidates a
pending launch. Run discovery again after a source or descriptor changes.

The safe tier asks for one-time approval for Skill activation, MCP discovery
and every MCP invocation. MCP tool annotations cannot lower the effect level.
MCP processes run with the host OS privileges and configured environment.
Opaque MCP sources and Skill activation are available to the standalone coding
role. Restricted graph roles use their own host-admitted capabilities.

The supported transport is MCP [stdio](https://modelcontextprotocol.io/specification/2025-06-18/basic/transports)
using the 2025-06-18 protocol. Harness supports bounded tool listing,
a subset of object JSON Schemas and text tool results. The client does not grant
server-initiated requests for roots, sampling or other host capabilities.
After an interrupted external call, use the CLI's `/resolve CALL` to record
the unknown outcome. Verify the server-side effect independently before
requesting another invocation.

In the offline scripted model, enter these messages in the regular CLI
with `--model scripted:test`. The example assumes a configured server with an
`echo` tool and a configured Skill named `review`.

```text
capabilities
skill review
mcp list notes
mcp call notes echo {"text":"hello"}
```
