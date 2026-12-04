# Flutter Agent Harness

A pure Dart runtime for adding tool-using agents to Flutter apps. The host supplies a model, tools, and an approval policy. Clients observe run events without managing the model loop.

## First milestone

From a Dart CLI, ask an agent to find text in a workspace, read the matching file, and propose an edit. The user can approve or deny the write. After a restart, the CLI can show what happened without repeating the edit. This milestone is planned; the runtime is not yet available.

| Increment | Acceptance example |
| --- | --- |
| Observe a run | A scripted model requests a file. The runtime passes the tool result back to the model and emits the final answer. An incomplete response never appears as a completed answer. |
| Explore a workspace | An agent can list directories, search text, and read matching lines. A read-only agent cannot acquire write access. Paths resolving outside its workspace are rejected. |
| Change a file | An approved write creates a file; an approved edit changes the expected version. Denial, cancellation before execution, or a stale version leaves the file untouched. |
| Recover a session | Reopening a session reproduces its recorded history. A completed write runs once. A write interrupted before its outcome was recorded is reported as unresolved. |
| Integrate a model | One real provider completes the same read-and-edit scenario through the CLI. Runtime tests use a deterministic model and require no credentials. |

Runs and tool calls need stable identifiers so future agents can exchange results without merging private histories. Additional model protocols, orchestration, shell execution, and Flutter bindings can build on this first end-to-end path.

## CLI demo acceptance

The milestone must include a documented command that runs from a fresh checkout against a disposable sample workspace. Its default mode uses a scripted model without credentials and exercises the same runtime and file tools as the live provider. The terminal shows the files searched, the proposed diff, the approval prompt, and the final result. Run it once with approval and once with denial, inspect the file after each run, then reopen the session to verify that replay does not write again.

## Development

Use test-driven development. Start with a failing test at the public entry point that describes an observable outcome. Confirm it fails for the intended reason, then introduce the smallest interface and implementation that make it pass. Refactor with the tests green.

For each test, identify the user-visible regression it catches and the relevant failure or boundary case. Deliver an increment only when the complete test suite passes. Keep all project files, examples, and contributor-facing text in English.
