# Flutter host integration

Use `flutter_agent_harness` from Dart code in your Flutter app. The package
does not depend on Flutter. Keep UI state in the host and close session and
capability resources when their owner is disposed.

## Generate structured output

Use `generateStructured` for an extraction or another turn that must return a
JSON value. The optional decoder converts validated JSON to your Dart type.

```dart
import 'package:flutter_agent_harness/harness.dart';

Future<StructuredResult<String>> extractCity(ModelClient client, String text) =>
    generateStructured(
      text,
      client: client,
      schema: {
        'type': 'object',
        'properties': {
          'city': {'type': 'string'},
        },
        'required': ['city'],
        'additionalProperties': false,
      },
      decode: (json) => (json as Json)['city'] as String,
    );

Future<void> showCity(ModelClient client, String text) async {
  switch (await extractCity(client, text)) {
    case StructuredSuccess(:final value):
      print(value);
    case StructuredFailure(:final kind, :final reason):
      print('$kind ($reason)');
  }
}
```

Omit `decode` to receive the validated JSON value. The same API accepts images,
tools, an approval callback, a cancellation token, and a deadline. Use
`maxTurns` to bound model requests, `maxOutputRepairs` to bound validation
feedback, and `tokenBudget` to gate requests by estimated token usage. The
SDK also checks the usage reported by the provider before returning a result.

The four built-in adapters request native output constraints with the given
schema. Models that reject the native format can continue with a JSON prompt.
Set `preferNativeOutput: false` for an endpoint known to require prompt-only
output. A refusal returns a typed failure. Truncation and invalid JSON can
consume a repair attempt. Every final value is checked locally against the
original schema before the decoder runs. Local references and recognized
formats are validated, and external references must be bundled into the
schema. Draft 7 is the default dialect. Parsed JSON numbers must retain their
decimal value in Dart. Tokens that would round, overflow, or underflow fail
validation.

For an embedded run with a host-owned event log, pass
`outputSchema: OutputSchema(schema)` to `Run`.

## Consume turn events

Create a `DurableSession` over a `SessionRepository`, or use `SessionStore`
and `DurableSession(directory)` for a native file-backed session. The host
provides a stable request ID for each message. Keep the ID for reconnection and
cancellation. Use a new ID for a new message or a fresh attempt after a
terminal failure.

```dart
import 'package:flutter_agent_harness/harness.dart';
import 'package:flutter_agent_harness/http_io.dart';
import 'package:flutter_agent_harness/providers/openai_chat.dart';

Future<TurnOutcome> sendMessage({
  required DurableSession session,
  required String requestId,
  required String message,
  required String apiKey,
  required Future<bool> Function(Json) askApproval,
  required void Function(Json) showAnswerDelta,
  required void Function(Json) showThinkingDelta,
  required void Function(Json) showSessionEvent,
  required Cancellation cancellation,
  PolicyOptions? policy,
}) {
  final client = OpenAiChatClient(
    'o4-mini',
    apiKey,
    ioTransport('https://api.openai.com/v1'),
    true, // SSE
    null, // Provider output limit
    thinkingLevel: ThinkingLevel.low,
  );
  return session.submit(
    requestId,
    message,
    null, // Supply the wire client below.
    askApproval,
    client: client,
    policy: policy,
    cancel: cancellation,
    onDelta: showAnswerDelta,
    onThinkingDelta: showThinkingDelta,
    onEvent: showSessionEvent,
  );
}
```

- `onDelta` emits ephemeral `textDelta` for streaming assistant text.
  `onThinkingDelta` emits ephemeral `thinkingDelta` with display text the
  provider supplies, including summaries returned in a nonstreaming result.
  Both use `text` and `attemptId`. Thinking never becomes an answer or a
  transcript row. Provider continuation data is managed by the runtime.
- `onEvent` delivers session events such as `toolStarted`,
  `approvalRequested`, `approvalDecided`, and `toolFinished`. Use the
  approval callback to show the proposal and return the user's decision.
  Use `modelUsageReported` for live cumulative usage and `modelResponded`
  or `modelAttemptFailed` for attempt outcomes.
- Group provisional output by `attemptId`. Clear or mark it when
  `modelAttemptFailed` or `modelAttemptAborted` closes that attempt. The
  failure event's `disposition` indicates whether the runtime will retry.
  Use `TurnOutcome.answer` with the terminal status for the final answer.
- Stop an active call with `cancellation.cancel()` or
  `await session.cancelAsync(requestId)`. To resume a paused turn, call
  `submit` with the same request ID and `resume: true` plus the current
  `expectedPauseSequence` when available. After reconnecting, restore committed
  events with `await session.read()`. The live thinking buffer belongs to the
  UI and may be discarded on disconnect.

## Require successful tool calls

Pass a synchronous host binding when you have independently verified a
relationship between specific calls. For example, the host can associate a
reviewed script with a particular write in its own workflow.

```dart
Future<TurnOutcome> sendWithChecks(
  DurableSession session,
  ModelClient client,
  String message,
  Future<String> Function(Json) decide,
  ({String scriptId, String writeId})? Function(ToolCallBatch) verifiedPair,
) => session.submit(
  newId(),
  message,
  null,
  (_) async => false,
  client: client,
  policy: PolicyOptions(decide: decide),
  bindToolDependencies: (batch) {
    final pair = verifiedPair(batch);
    return pair == null ? {} : {pair.scriptId: [pair.writeId]};
  },
);
```

Use `batch.sessionId`, `batch.runId` and immutable `batch.calls` to verify the
current target. Each view has a local `toolCallId`, name, arguments and an
`argumentsRedacted` flag. Sources must be earlier local IDs in this batch or
in `batch.previous` from the same run. Never infer edges from model text,
paths, ordering or provider IDs. Supply the binder on each submit for new
responses. Recovery uses the saved batch without calling the binder again.
GraphPlan artifact bindings apply only to graph tasks.

All sources must finish with `status: ok` and a zero exit code if present.
Normal tool availability, approval and execution checks still apply.
A nonempty dependency declaration replaces whole-batch revision for that
response. Denial feedback stays on the denied call. With no binding or an
empty declaration, `decideWithReason` still revises the entire remaining batch.

A blocked call emits `toolFinished` without a proposal or approval. Its name
is on the event. Its result contains `status: skipped`, `toolCallId`, and
`reason` (`dependencyDenied`, `dependencyFailed`, `dependencyPending`,
`dependencyUnknown` or `invalidDependency`). A verified root cause also
includes `dependencyToolCallId`. An unanswered approval remains pending.
Reconcile uncertain effects before resuming. Reconciliation alone never
establishes success.

## Edit a completed reply

Render `(await session.read()).visibleTurns` in turn order. Each
`TranscriptTurn` has a stable `runId`, the original `userMessage` and
`images`, the effective `answer`, and a `version` that changes when the
reply is edited. `adapter` and `model` describe the selected client when
known. `responseModel` reports the provider's model identity when supplied.

Use the sequence from the snapshot the user acted on. Reload after an edit
or after a busy or stale-sequence error.

```dart
// Regenerate with the model currently selected in the host.
await session.regenerate(
  runId: selectedTurn.runId,
  expectedSequence: displayedTranscript.sequence,
  client: selectedClient,
  cancel: cancellation,
  model: selectedModelId, // Optional for built-in wire clients.
);

// Delete the assistant reply; the user question stays visible.
final beforeDelete = await session.read();
final operationId = await session.deleteTurn(
  runId: selectedTurn.runId,
  expectedSequence: beforeDelete.sequence,
);

// The undo button can also use visibleTurns' deleteOperationId after reopening.
final beforeUndo = await session.read();
await session.undoDelete(
  operationId: operationId,
  expectedSequence: beforeUndo.sequence,
);
```

- The session writer checks the expected sequence and requires an idle
  session with work resolved, including queued follow-ups. A stale sequence,
  an ineligible turn, or an invalid undo ID raises `StateError`. A competing
  writer raises `SessionBusy`.
- Regeneration makes one text-only attempt. The original turn must be a
  completed exchange without attachments, tools, or applied inputs.
  The selected client receives the effective text before the target and
  its original user message. If a stored input digest shows the original
  message was redacted, regeneration raises `StateError` before calling
  the model. The tool schema is empty. Tool responses, failed replies, and
  cancellation before the replacement is handed to the journal leave the
  current answer visible. Cancel via the supplied `Cancellation` and
  handle model failures as `ModelError`.
- The session reserves estimated input plus `outputReserve` (default 8192)
  against its configured limits. Capped sessions use the original task
  ledger when one is required. Set the provider's output limit on the
  client. The attempt settles provider usage when reported, with estimates
  for missing counts. Pass `prices` when the selected model's pricing
  differs from the session rates. If the host process exits during an
  attempt, an unsettled reservation still counts at its estimated amount.
- Deletion hides the answer and that turn's associated assistant tool
  exchanges from future model context. Undo restores them in place and
  keeps later turns. Neither operation executes tools. Edits invalidate
  earlier compaction summaries and cached history-search results.
- Branching uses the selected journal cutoff. For visible conversation
  points use `userSequence` or `answerSequence`, and for a deletion
  use its turn's `version`. Branches inherit the edits and active
  undo IDs recorded by their cutoff and can edit their own copy.
- Edits are append-only. Keep using `events` for audit and recovery,
  and use `visibleTurns` for display. A duplicate submit still returns
  its original receipt. Edits leave written files and other tool effects
  in place. Later replies can contain their own references to earlier text.

## Configure providers

All four clients accept `thinkingLevel`, `thinkingBudget`, `extraHeaders`
and `endpointPath` as named options. Existing positional constructors and
mutable `thinkingBudget` remain available. Choose an eligible model when
enabling thinking. `off` omits thinking configuration unless an explicit
legacy budget takes precedence. Provider defaults still apply.

| Client | Thinking request |
| --- | --- |
| `AnthropicClient` | An explicit positive budget takes precedence. Otherwise low, medium, and high request 1,024, 4,096, and 8,192 tokens respectively. The budget stays below the output limit, with a minimum of 1,024. A nonpositive budget, an output limit of 1,024 or less, or tool history missing an Anthropic continuation omits the config. |
| `GeminiClient` | Supported Gemini 3 Pro and Flash text models use `thinkingLevel` and request thoughts. The original Gemini 3 Pro maps medium to high. Gemini 3.1 Pro accepts medium. Supported Gemini 2.5 Pro and Flash variants use the explicit budget ahead of the same level-to-token defaults, with model-specific bounds. Use `-1` for a dynamic budget or `0` to omit the config. |
| `OpenAiChatClient` | Sends `reasoning_effort` when enabled. Accepts gateway display fields `reasoning_content` or `reasoning`. Set `includeStreamUsage: false` for gateways that reject `stream_options`. |
| `OpenAiResponsesClient` | Sends the selected effort and requests `summary: 'auto'` when enabled. |

OpenAI Chat replays a tool-calling assistant message's nonempty
`reasoning_content` alongside its tool calls on later requests in the same
user turn. A new user message ends replay for earlier turns. The `reasoning`
alias and final-answer thinking are display-only.

See the [Gemini model thinking levels](https://ai.google.dev/gemini-api/docs/thinking) for Gemini model support. Both OpenAI clients use the level for effort. Provider and gateway support for
displayable thoughts and usage varies. Empty tool inventories omit tool
declarations and their associated request options.

A relative `endpointPath` appends to the configured transport base path. A
leading slash selects a path from the same origin root. A query string is
allowed. Keep credentials in headers, and configure the trusted origin through
`ioTransport`. Provider count requests keep their standard paths. Header names
match case-insensitively. Provider-generated headers (including authentication
when a key is supplied) and transport-managed headers take precedence over
extras. For other duplicates, the last supplied value wins. Pass an empty key
to use custom authentication. The runtime treats extra header values as
sensitive by default, including names it cannot classify.

When supplying public attribution in `extraHeaders`, opt in with
`publicAttributionHeaders: const {'X-Title', 'HTTP-Referer'}` on any of the
four clients. Names match case-insensitively. Use only the names you intend to
publish and supply values such as a public app name or public site URL without
credentials, private paths, or query secrets. This allows matching text to
appear in UI and session history. Other names are rejected, and Bearer or
Basic values remain sensitive even in opted-in attribution headers. Avoid
logging transport arguments or raw provider frames in host code.

## Configure Skills and MCP

Supply workspace-relative Skill directories and a map of registered MCP
sources in the private host configuration passed to `LocalCapabilities`.
Add the capability tools with
`PolicyOptions(capabilities: capabilities.tools)` when submitting the turn.
Use `skillDirectories` for host-defined discovery roots or `SkillSource` for
hosted Skill content. See [Local capabilities](local-capabilities.md) for
frontmatter, environment references and approval behavior.

```dart
import 'package:flutter_agent_harness/harness.dart';

Future<List<Json>> probeNotes(
  LocalCapabilities capabilities,
  HarnessPolicy policy,
  Cancellation cancellation,
) => capabilities.probeMcpServer(
  {
    'type': 'streamable-http',
    'url': 'https://notes.example/mcp',
    'secretEnv': ['NOTES_API_TOKEN'],
    'headers': {'Authorization': r'Bearer ${NOTES_API_TOKEN}'},
  },
  policy: policy,
  cancellation: cancellation,
);
```

Supply the environment values through `LocalCapabilities(environment: ...)`.
Use the workspace's `HarnessPolicy` for executable and working-directory
resolution. The probe takes one source object and returns its tool names,
descriptions and normalized input schemas. It opens and closes its own
connection and leaves the registered capability catalog alone. Run probes
only for sources the host user has chosen. A stdio probe launches the supplied
executable. Use `type: 'sse'` for legacy SSE or `type: 'stdio'` with
`command`, `args` and optional `cwd` for a child process.
`timeout` bounds the exchange up to five seconds. Connection teardown follows
both successful and failed probes.

## Platform support

- Desktop Flutter can use Dart IO, native file-backed sessions, and stdio
  servers when the executable and OS permissions allow them.
- Native iOS and Android can use provider HTTP and remote MCP with platform
  network permissions. Use app-private storage or a host repository. Keep
  subprocess-based tools and stdio MCP out of mobile app configurations.
- Flutter web cannot import the native IO host stack. Run Harness on a host
  service and relay approved UI events to the browser. Keep provider and MCP
  credentials on the service.
