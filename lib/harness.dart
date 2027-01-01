/// Embedded host API. File-based CLI adapters are optional.
library;

export 'agent.dart';
export 'engine.dart';
export 'durable.dart'
    show
        DurableSession,
        ExpertHandoff,
        ExpertOwnership,
        ExpertEffectPending,
        PendingExpertEffect,
        ExpertRoutes,
        ExpertLimits,
        TurnOutcome,
        UnknownEffect,
        WorkspaceEffectConflict,
        GrantRecoveryRequired;
export 'runtime.dart'
    show
        BindToolDependencies,
        ToolCallBatch,
        ToolCallView,
        BufferedEventLog,
        ToolContext,
        ToolMeta,
        SideEffect,
        PolicyGate,
        ToolSuspension,
        HostFailure,
        ToolFailure,
        Cancellation;
export 'storage.dart' hide JournalBuffer;
export 'session_repository.dart'
    show
        Sessions,
        FileSessionRepository,
        SessionRepository,
        SessionEffectRecovery,
        AuthorizeEffectReceipt,
        ExternalEffect,
        WorkspaceEffectIndex,
        WorkspaceEffectLease;
export 'continuations.dart' show Continuations;
export 'session.dart' show SessionStore, SessionJournal;
export 'transcript.dart' show Transcript, TranscriptTurn;
export 'graph.dart';
export 'graph_io.dart';
export 'memory.dart';
export 'policy_host.dart' show HarnessPolicy, PolicyOptions;
export 'rules.dart' show Rules, RuleStore;
export 'runtime.dart' show newId;
export 'capability.dart';
export 'configuration.dart';
export 'local_capabilities.dart'
    show
        LocalCapabilities,
        ConditionalSkillSource,
        SkillSource,
        SkillDocument,
        SkillDirectory;
export 'http_transport.dart' show WireClient, Transport, HttpStatusError;
export 'model.dart'
    show
        TokenCounter,
        ModelInstructions,
        StreamingMode,
        StructuredModelClient,
        ModelError,
        ResponseModelReported,
        ModelDelta,
        TextDelta,
        ThinkingDelta,
        ThinkingLevel,
        CallFragment,
        AttemptCompleted,
        UsageReported,
        CitationReported;
export 'workspace.dart' show Workspace;
export 'hooks.dart';
export 'watcher.dart';
export 'external_agent.dart';
export 'schedule.dart';

export 'strategy.dart';

export 'output_schema.dart';
export 'structured_output.dart';
