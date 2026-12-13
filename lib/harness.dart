/// Embedded host API. File-based CLI adapters are optional.
library;

export 'engine.dart';
export 'durable.dart' show DurableSession, TurnOutcome, UnknownEffect;
export 'runtime.dart'
    show
        BufferedEventLog,
        ToolContext,
        ToolMeta,
        SideEffect,
        PolicyGate,
        ToolSuspension,
        ToolFailure;
export 'storage.dart' hide JournalBuffer;
export 'session_repository.dart'
    show Sessions, FileSessionRepository, SessionRepository;
export 'session.dart' show SessionStore, SessionJournal;
export 'transcript.dart' show Transcript;
export 'graph.dart';
export 'graph_io.dart';
