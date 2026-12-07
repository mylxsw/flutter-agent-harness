# Local capabilities in Harness

Use `/skills` to list available Skill names, descriptions, and sources in either
terminal mode. Ask the model to list its capabilities to get the same Skill
metadata alongside built-in tools and configured MCP source IDs. Catalog
discovery reads only Skill frontmatter and starts no processes.

Harness looks for a `SKILL.md` in each named directory directly below
`.agents/skills`. Discovery starts at the active workspace (the current
directory by default), visits each parent through the nearest Git worktree
root, and then visits `~/.agents/skills`. Outside Git, the project scope is
the active workspace alone. Explicit workspace entries take precedence, then
the closest project entry, then its parents, then the user directory. Each
name is exposed once.

Configure additional sources in your private Harness settings file outside the workspace.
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
      "skills": { "lint": "custom-skills/lint" },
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

In a standard Skill, YAML frontmatter between `---` delimiters provides
a `name` matching the directory and a `description`. Quoted and block
scalar descriptions work. Explicit entries keep their configured ID and their
workspace-relative path. Discovery rejects symbolic links within a search
scope. Workspace file deny rules apply to Skill reads in the active workspace.
The host admits only the standard search directories for Skills outside it,
and those paths remain unavailable to ordinary workspace file tools.

The `/skills` listing and capability discovery expose Skill metadata only.
To trust a Skill in a standard `.agents/skills` directory, set `trustedSkills`
under the workspace's entry
in the private configuration. Map the Skill directory name to the lowercase
SHA-256 of the complete `SKILL.md` file. You can compute the digest with
`shasum -a 256 .agents/skills/review/SKILL.md`.

A matching pin allows automatic activation in `semi_auto` and `yolo`.
The `safe` tier always asks. A discovered Skill without a matching pin also
requires confirmation. Harness revalidates the bytes and pin before activation
and applies tool policy independently to each action the Skill suggests.

`mcp_discover` shows the executable, arguments and working directory before it
starts an approved stdio process. It returns qualified IDs, input schemas and
revision tokens. `mcp_invoke` uses one ID, its revision token and an argument
object. The CLI reuses the connection while its configuration fingerprint matches.
Connected tools also appear directly as `mcp__SERVER__TOOL` in the next model request.
Both invocation forms resolve the same resource and apply the tool approval policy. Both CLI approval prompts show a bounded preview of the pending arguments.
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

Harness negotiates MCP 2025-06-18, 2025-03-26 or 2024-11-05 over
stdio, Streamable HTTP (JSON or SSE responses), or legacy HTTP+SSE.
A list-changed notification refreshes connected tool schemas before the next
model request. The host also validates the live descriptor before each call.
Local schema definitions are expanded within depth and byte limits. The host
validates unions and constants and omits default and format annotations from
model schemas. Tool results expose text. Server-initiated requests for host
capabilities receive a method-not-supported response.

Use `harness mcp list` or `/mcp` to inspect configured sources. Add a user
server with `harness mcp add notes notes-server -- --stdio`, or use HTTP:

```sh
harness mcp add notes https://notes.example/mcp --key-env NOTES_TOKEN
harness mcp test notes
harness mcp remove notes
```

The HTTP example saves an Authorization header template and the environment
variable name. To set other headers, edit the user settings:

```json
{
  "mcpServers": {
    "notes": {
      "url": "https://notes.example/mcp",
      "headers": {"X-API-Key": "${NOTES_TOKEN}"},
      "secretEnv": ["NOTES_TOKEN"]
    }
  }
}
```

Project configurations use the same `mcpServers` object in `.mcp.json` at
the Git worktree root (or the workspace directory outside Git). Inspect the
entry, run `harness mcp list`, and authorize its displayed hash with
`harness mcp trust NAME FINGERPRINT`. Trust applies to that server definition
in the current workspace. Editing the definition requires a new authorization.
Workspace `capabilities[workspace].mcpServers` entries override the older
workspace `mcp` entries, followed by trusted project entries and global
`mcpServers`. Listing never starts a server. `/mcp test NAME` connects the
current session. The standalone test command closes its connection on exit.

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


The Skill format follows the [Agent Skills specification](https://agentskills.io/specification).
Search locations follow [Codex](https://developers.openai.com/codex/skills).
Workspace precedence and activation consent follow [Gemini CLI](https://github.com/google-gemini/gemini-cli/blob/main/docs/cli/skills.md).
Metadata listing and on-demand instructions follow [Pi](https://github.com/earendil-works/pi/blob/main/packages/coding-agent/docs/skills.md).
