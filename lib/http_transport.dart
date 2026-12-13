import 'dart:convert';
import 'runtime.dart';
import 'model.dart';

typedef Transport =
    Stream<Json> Function(
      String path,
      Map<String, String> headers,
      Json body,
      bool streaming,
      Cancellation cancel,
    );

class HttpStatusError extends ModelError {
  final Object? payload;
  HttpStatusError(
    super.kind,
    this.payload, {
    super.httpStatus,
    super.retryAfter,
  });
}

String? errorCode(Object? error) {
  if (error is! Map) return null;
  for (final key in ['code', 'type', 'status']) {
    final value = error[key];
    if (value is String) return value;
  }
  return null;
}

abstract class WireClient
    implements ModelClient, StreamingMode, TokenCounter, ModelInstructions {
  // Some sources (e.g. Gemini) legitimately omit IDs. Adapters that
  // require one must use the same stable ID for the call and its response.
  String requiredCallId(Json call) => call['providerId'] ?? call['toolCallId'];

  Map<String, String> get errorKinds;
  ModelError mappedError(
    Object? payload, [
    ModelError fallback = const ModelError('protocol'),
  ]) => ModelError(
    errorKinds[errorCode(payload)] ?? fallback.kind,
    httpStatus: fallback.httpStatus,
    retryAfter: fallback.retryAfter,
  );

  Stream<Json> frames(
    String endpoint,
    Json body,
    bool stream,
    Cancellation cancel,
  ) async* {
    try {
      await for (final frame in transport(
        endpoint,
        headers,
        body,
        stream,
        cancel,
      )) {
        yield frame;
      }
    } on HttpStatusError catch (e) {
      throw mappedError(e.payload, e);
    }
  }

  @override
  String? instructions;
  bool providerCounting = false;
  int? thinkingBudget;
  String? get countPath => null;
  Json countBody(Json request) => request;
  int? tokenCount(Json response) => null;
  @override
  Future<int?> countInput(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async {
    final endpoint = countPath;
    if (!providerCounting || endpoint == null) return null;
    return tokenCount(
      await frames(
        endpoint,
        countBody(request(history, schemas)),
        false,
        cancel,
      ).single,
    );
  }

  final String model, key;
  final Transport transport;
  final bool streaming;
  final int? maxOutputTokens;
  WireClient(
    this.model,
    this.key,
    this.transport,
    this.streaming,
    this.maxOutputTokens,
  );
  String get path;
  Map<String, String> get headers;
  Json request(List<Json> messages, Map<String, Json> tools);
  Stream<ModelDelta> decode(Stream<Json> frames);
  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) => decode(frames(path, request(history, schemas), streaming, cancel));
}

Iterable<Json> calls(Json message) =>
    (message['calls'] as List? ?? []).cast<Json>();
String arguments(Json call) => jsonEncode(call['arguments']);
