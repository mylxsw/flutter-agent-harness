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
- If an MCP write loses its response, the workspace blocks new turns until
  the effect is reconciled. Reopen the original session with its authorized
  definition and use `/resolve CALL` after checking the external system.
  This records the unknown outcome without calling the MCP tool again.

Named runs use the local runtime. Workspace and shell tools, project hooks,
and task delegation are outside the named tool surface. Definitions and
admitted source configuration are bound to the journal. After revocation or
an incompatible edit, start a new session with the revised authority.

## Recovering an effect after revocation

A trusted host can acknowledge a manually verified external capability receipt with
`SessionEffectRecovery.file` or `SessionEffectRecovery.stored`. This operation
needs the original workspace, session, tool-call ID, recorded capability ID and revision, effect type,
and an opaque operator receipt ID. Supply a host authorization callback for that exact receipt.
Keep the recovery operation outside member and model entry points. It records
an acknowledgment without restoring the member, returning its transcript,
or reissuing the tool call. Repeated acknowledgments with the same receipt
leave one audit record.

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
`Sessions.create` and `DurableSession.stored`. A child uses a live grant from a budgeted parent turn. Call
`parentSession.authorizeChild()` while that turn is active and pass the grant
as `parentAuthority` when binding the child in the same workspace. The child
uses the parent's remaining budget and inherits its deadline, permission mode
and capability restrictions. The grant expires when the parent turn ends.
Reopen with a fresh valid grant from the same parent session and revision.
Keep the same `authorityRevision` only while the model factory and authority
remain equivalent. Supply `memorySource` to load trusted memory using the
immutable binding identity. Use `binding.buildClient()` when passing an explicit
model client for a turn or compaction. For Skills or MCP, pass `PolicyOptions(agent: binding,
capabilities: sources.tools)` to the turn and close the host-owned
`LocalCapabilities` when releasing its session.

## Persistent expert handoff

Add optional request prefixes to the same private configuration. Prefixes are
case-insensitive. A separator such as a space or colon ends the prefix.

```json
{
  "schemaVersion": 2,
  "defaultModel": "scripted:test",
  "agents": {
    "proofreader": {
      "model": "scripted:test",
      "instructions": "Proofread the sentence the user supplied."
    }
  },
  "expertRoutes": {
    "proofreader": ["proofread"]
  }
}
```

Open `harness --standalone --config /path/to/config.json` and send
`proofread: This are ready.` Send another message, quit, and reopen with
`--continue`. The proofreader receives follow-ups through the same logical
session. Use `/agent` to see the owner, Esc or Ctrl+C to stop a running turn,
`/resume-expert` to resume a paused expert turn, and `/return` to cancel a
paused turn and return to the primary. Use `/resolve-expert` to list outstanding expert call IDs. Check a lost
outcome with the external system before entering `/resolve-expert CALL RECEIPT`. The receipt
is an operator reference to that check. For an expert removed from the
configuration, the primary can still cancel and return after reconciliation.

A request with no matching prefix stays with the primary. If more than one
expert matches, specify a unique prefix. While the expert owns the session,
all follow-ups stay with that expert, including messages that start with a
different route prefix. Named member switching with `/agents` opens another
session. A delegated task has its own result and leaves the caller in control.

The expert receives the routed user message and its own subsequent history.
Each activation has a scoped transcript, model, memory, and capability
policy. The primary retains the logical session ID and handoff receipts.
The same session token or cost cap covers both owners. A cost-metered
session requires prices for the expert model. Paused turns retain their
original turn limits and deadline.

### Dart SDK

The portable constructor uses the same journal store for the primary and
expert. Use `ExpertHandoff.file` with a file-backed primary session. Set
`DurableSession.effectDirectory` to the shared root if the primary journal
lives in a named member directory.

```dart
final conversation = ExpertHandoff.stored(
  primary,
  ExpertRoutes({'proofreader': ['proofread']}),
  (name) => bindings[name]!,
  sessions,
);

final request = newId();
const text = 'proofread: This are ready.';
final result = await conversation.dispatch(
  request,
  text,
  limits: (
    maxTurns: null,
    tokenBudget: 1000,
    costLimit: null,
    deadline: DateTime.now().add(const Duration(minutes: 1)),
  ),
  run: (expert, limits) => expert.submit(
    request,
    text,
    null,
    (_) async => false,
    outputReserve: 64,
  ),
) ?? await primary.submit(request, text, null, (_) async => false);

print(result.answer);
await conversation.returnToPrimary();
```

Supply the original request ID and input when retrying. Bind the primary
and expert to live host authorization checks so revocation fences model
output and tool execution. Use a trusted host callback for
`acknowledgeEffect` to authorize the exact external receipt. The handoff
callback runs under the primary journal lease. Await its turn and keep the
expert session within the callback.
