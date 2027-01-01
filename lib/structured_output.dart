import 'budget.dart';
import 'http_transport.dart' show WireClient;
import 'model.dart';
import 'output_schema.dart';
import 'runtime.dart';

sealed class StructuredResult<T> {
  const StructuredResult();
}

final class StructuredSuccess<T> extends StructuredResult<T> {
  const StructuredSuccess(this.value);

  final T value;
}

enum StructuredFailureKind {
  invalidSchema,
  validation,
  decoding,
  refused,
  incomplete,
  limit,
  cancelled,
  runFailed,
}

final class StructuredFailure<T> extends StructuredResult<T> {
  const StructuredFailure(this.kind, this.reason, {this.detail});

  final StructuredFailureKind kind;

  /// A machine-readable reason, such as `tokenBudget` or `maxOutputTokens`.
  final String reason;

  /// A diagnostic that excludes the rejected answer.
  final String? detail;
}

/// Generates one final JSON value matching [schema]. With no [decode], the
/// success contains the decoded JSON value. With [decode], the caller's
/// decoder runs once after validation and determines the success type.
///
/// Native constraints are attempted when supported. The fallback prompts the
/// model for JSON and allows up to [maxOutputRepairs] validation repairs.
/// [maxTurns] also caps requests for tool calls and provider retries.
/// [tokenBudget] includes estimated input and reserved output on admission.
/// Pass [outputReserve] for clients with a different output cap.
Future<StructuredResult<T>> generateStructured<T>(
  String input, {
  required ModelClient client,
  required Object? schema,
  T Function(Object? json)? decode,
  List<ImageContent> images = const [],
  Map<String, Tool> tools = const {},
  Future<bool> Function(Json)? approve,
  PolicyGate? policy,
  Cancellation? cancellation,
  DateTime? deadline,
  int maxTurns = 12,
  int maxOutputRepairs = 2,
  int? tokenBudget,
  int? outputReserve,
  bool preferNativeOutput = true,
}) async {
  final OutputSchema compiled;
  try {
    compiled = schema is OutputSchema ? schema : OutputSchema(schema);
  } on FormatException catch (error) {
    return StructuredFailure(
      StructuredFailureKind.invalidSchema,
      'invalidSchema',
      detail: error.message,
    );
  }
  if (tokenBudget != null && tokenBudget < 0)
    throw ArgumentError.value(tokenBudget, 'tokenBudget');
  final reserve =
      outputReserve ??
      (client is WireClient ? client.maxOutputTokens : null) ??
      8192;
  if (reserve < 1) throw ArgumentError.value(reserve, 'outputReserve');

  final log = MemoryLog();
  final ledger = tokenBudget == null
      ? null
      : BudgetLedger(log.sessionId, tokenBudget, (_, _) {}, const []);
  final instructions = client is ModelInstructions
      ? (client as ModelInstructions).instructions
      : null;
  final status = await Run(
    client: client,
    log: log,
    cancellation: cancellation,
    deadline: deadline,
    tools: tools,
    approve: approve,
    policy: policy,
    outputSchema: compiled,
    preferNativeOutput: preferNativeOutput,
    maxOutputRepairs: maxOutputRepairs,
    maxTurns: maxTurns,
    ledger: ledger,
    instructionTokenEstimate: tokens(instructions ?? ''),
    outputReserve: reserve,
    nonInteractive: true,
    strictLimits: true,
    logDeltas: false,
  ).execute(input, images: images);
  if (status == 'cancelled') {
    return const StructuredFailure(
      StructuredFailureKind.cancelled,
      'cancelled',
    );
  }
  final end = log.events.lastWhere(
    (event) => event['type'] == 'runFinished' || event['type'] == 'runPaused',
  );
  if (status != 'completed') {
    final reason =
        end['limit'] as String? ?? end['reason'] as String? ?? status;
    final kind = switch (reason) {
      'answerValidation' => StructuredFailureKind.validation,
      'refusal' || 'contentFilter' => StructuredFailureKind.refused,
      'deadline' ||
      'maxTurns' ||
      'tokenBudget' ||
      'costBudget' => StructuredFailureKind.limit,
      _ when status == 'incomplete' => StructuredFailureKind.incomplete,
      _ => StructuredFailureKind.runFailed,
    };
    return StructuredFailure(
      kind,
      reason,
      detail: switch (end['detail']) {
        final String detail => detail,
        _ => null,
      },
    );
  }

  final Object? value;
  try {
    // Validate the exact value that survived runtime evidence redaction.
    value = compiled.decode(end['answer'] as String? ?? '');
  } on FormatException catch (error) {
    return StructuredFailure(
      StructuredFailureKind.validation,
      'answerValidation',
      detail: error.message,
    );
  }
  try {
    return StructuredSuccess(decode == null ? value as T : decode(value));
  } catch (_) {
    return const StructuredFailure(
      StructuredFailureKind.decoding,
      'decoderFailed',
    );
  }
}
