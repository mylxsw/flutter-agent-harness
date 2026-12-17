# Named agents

A named agent runs in a separate durable session with its own model, prompt,
thinking level, tool allowlist and memory. Add definitions to the private
Harness configuration outside the project. Model names use the existing
connection/model or alias syntax. Run `harness agents` to list the definitions.

```json
{
  "schemaVersion": 2,
  "agents": {
    "proofreader": {
      "model": "scripted:test",
      "instructions": "Proofread the supplied text.",
      "thinkingLevel": "low",
      "tools": ["history_search", "capability_discover", "skill_activate"],
      "skills": ["editorial"]
    },
    "copywriter": {
      "model": "scripted:test",
      "instructions": "Write concise copy.",
      "tools": ["capability_discover", "mcp_discover", "mcp_invoke"],
      "mcp": ["notes"]
    }
  }
}
```

Use `harness --config /path/to/config.json --agent proofreader` and enter a
message. The scripted adapter runs offline. Choose a configured model to
apply the brief and thinking settings to provider requests. The skills and MCP
entries reference sources admitted by the existing [capability configuration](local-capabilities.md).
Each list admits the exact names it contains. A permitted MCP server can
publish its direct tools through discovery when `mcp_invoke` is enabled.

In the full-screen terminal, `/agents` opens the member picker. Enter selects
a member and Esc returns to the session. `/agent` shows the selected member,
allowlists, and session ID. In plain mode use `/agents NAME`. Use
`--standalone` to start an ordinary terminal that can select a member later.

```sh
harness --config /path/to/config.json --agent proofreader exec "Review this sentence"
harness --config /path/to/config.json --agent proofreader --continue
harness --config /path/to/config.json --agent proofreader --session SESSION_ID
```

- The first message creates the journal. Use `--continue`, `--session`, or
  `/sessions` to reopen it as the same member in the same workspace.
- Esc stops the active terminal turn. `/new` and `/exit` release the active
  session and MCP connections. Start another process to reopen the journal.
- `/archive` closes the active journal and excludes it from future resumes.
  The old journal stays on disk as an audit record.
- `/memory` edits the selected member's Markdown memory. `/memory show`
  displays the path and the loaded text. Member memory and prompt recall
  are scoped to the workspace and definition revision.
- Model budgets, approval checks, cancellation, and normal turn limits
  still apply. The optional `permissionMode` caps the member's mode and
  defaults to `default`. The host's mode and deny rules can narrow it further.

Named runs use the local runtime. Workspace and shell tools, project hooks,
and task delegation are outside the named tool surface. Definitions and
admitted source configuration are bound to the journal. After revocation or
an incompatible edit, start a new session with the revised authority.

## Dart host

`AgentDefinition.fromRole` can reuse an existing role's client factory. A host
can also construct a definition directly. Example for the file adapter:

```dart
final member = AgentDefinition(
  name: 'proofreader',
  model: 'local/mock',
  instructions: 'Proofread the supplied text.',
  tools: ['history_search'],
  createClient: (model, instructions, thinking) =>
      createHostModel(model, instructions, thinking),
);
final binding = member.bindDirectory(workspace);
final directory = sessionStore.create(workspace, agent: binding);
final session = DurableSession(directory, store: sessionStore, agent: binding);
try {
  await session.submit(newId(), 'Review this sentence.', null, (_) async => false);
} finally {
  await session.close();
}
```

For portable storage pass a binding from `bind(workspace: logicalId)` to
`Sessions.create` and `DurableSession.stored`. Include the parent session ID
when your host opens a member on behalf of a parent. Use the same binding on
reopen. A dynamic host can supply an opaque authority revision and a synchronous
authority check. For Skills or MCP, pass `PolicyOptions(agent: binding,
capabilities: sources.tools)` to the turn and close the host-owned
`LocalCapabilities` when releasing its session.
