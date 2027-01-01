import 'dart:async';
import 'dart:convert';
import 'runtime.dart';
import 'model.dart';

export 'model.dart' show ThinkingDelta, ThinkingLevel;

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

/// Couples a response to its originating request, including any native
/// output format. Concurrent requests never share mutable decoder state.
final class WireFrames extends StreamView<Json> {
  final String endpoint;
  final Json body;
  final Cancellation cancel;
  WireFrames._(super.stream, this.endpoint, this.body, this.cancel);
}

abstract class WireClient
    implements
        ModelClient,
        StreamingMode,
        TokenCounter,
        ModelInstructions,
        ModelCredentialSource {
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
  ) => WireFrames._(
    _send(endpoint, body, stream, cancel),
    endpoint,
    body,
    cancel,
  );

  Stream<Json> _send(
    String endpoint,
    Json body,
    bool stream,
    Cancellation cancel,
  ) async* {
    try {
      await for (final frame in transport(
        endpoint,
        _requestHeaders,
        body,
        stream,
        cancel,
      )) {
        yield frame;
      }
    } on HttpStatusError catch (e) {
      throw mappedError(e.payload, e);
    } on ModelError {
      rethrow;
    } catch (_) {
      throw ModelError(cancel.cancelled ? 'cancelled' : 'protocol');
    }
  }

  @override
  String? instructions;
  bool providerCounting = false;
  ThinkingLevel thinkingLevel;
  int? thinkingBudget;
  String? get thinkingEffort =>
      thinkingLevel == ThinkingLevel.off ? null : thinkingLevel.name;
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
  final Map<String, String> extraHeaders;
  final String? endpointPath;
  final Set<String> _publicAttributionHeaders;
  static const _attributionHeaderNames = {'x-title', 'http-referer'};

  static const _transportHeaders = {
    'accept',
    'content-type',
    'host',
    'content-length',
    'transfer-encoding',
    'connection',
    'upgrade',
    'proxy-authorization',
    'proxy-connection',
    'expect',
    'trailer',
    'te',
  };

  Map<String, String> get _customHeaders {
    final reserved = {
      ..._transportHeaders,
      ...headers.keys.map((h) => h.toLowerCase()),
    };
    return {
      for (final entry in extraHeaders.entries)
        if (!reserved.contains(entry.key)) entry.key: entry.value,
    };
  }

  Map<String, String> get _requestHeaders => {..._customHeaders, ...headers};

  @override
  Iterable<String> get credentialValues sync* {
    if (key.isNotEmpty) yield key;
    for (final MapEntry(key: name, :value) in _customHeaders.entries) {
      final trimmed = value.trim();
      final auth = RegExp(
        r'^(Bearer|Basic) +(.+)$',
        caseSensitive: false,
      ).firstMatch(trimmed);
      if (auth == null && _publicAttributionHeaders.contains(name)) continue;
      if (value.isNotEmpty) yield value;
      if (trimmed.isNotEmpty && trimmed != value) yield trimmed;
      if (auth != null) yield auth[2]!;
    }
  }

  WireClient(
    this.model,
    this.key,
    this.transport,
    this.streaming,
    this.maxOutputTokens, {
    this.thinkingLevel = ThinkingLevel.off,
    this.thinkingBudget,
    Map<String, String> extraHeaders = const {},
    Set<String> publicAttributionHeaders = const {},
    String? endpointPath,
  }) : endpointPath = endpointPath == null
           ? null
           : endpointReference(endpointPath).toString(),
       extraHeaders = Map.unmodifiable({
         for (final entry in extraHeaders.entries)
           entry.key.toLowerCase(): entry.value,
       }),
       _publicAttributionHeaders = Set.unmodifiable(
         publicAttributionHeaders.map((name) => name.toLowerCase()),
       ) {
    if (!_attributionHeaderNames.containsAll(_publicAttributionHeaders)) {
      throw ArgumentError(
        'Only X-Title and HTTP-Referer can be public attribution',
      );
    }
    for (final entry in this.extraHeaders.entries) {
      if (!RegExp(r"^[!#$%&'*+.^_`|~0-9a-z-]+$").hasMatch(entry.key) ||
          entry.value.contains(RegExp(r'[\u0000-\u001f\u007f-\uffff]'))) {
        throw ArgumentError('Invalid extra HTTP header');
      }
    }
  }
  String get path;
  Map<String, String> get headers;
  Json request(List<Json> messages, Map<String, Json> tools);
  Stream<ModelDelta> decode(Stream<Json> frames);
  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) => decode(
    frames(endpointPath ?? path, request(history, schemas), streaming, cancel),
  );
}

/// Adds request-local structured output to a wire adapter.
mixin StructuredWireOutput on WireClient implements StructuredModelClient {
  Json structuredRequest(
    List<Json> messages,
    Map<String, Json> tools,
    Json outputSchema,
  );

  @override
  Stream<ModelDelta> streamStructured(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel, {
    required Json outputSchema,
  }) => decode(
    frames(
      endpointPath ?? path,
      structuredRequest(history, schemas, outputSchema),
      streaming,
      cancel,
    ),
  );
}

/// Validates a request target without including it in exception messages.
Uri endpointReference(String path) {
  final reference = Uri.tryParse(path);
  if (reference == null ||
      reference.hasScheme ||
      reference.hasAuthority ||
      reference.hasFragment ||
      reference.path.isEmpty ||
      path.startsWith('//') ||
      path.contains(RegExp(r'[\\\u0000- \u007f]'))) {
    throw const FormatException(
      'Expected an HTTP endpoint path and optional query',
    );
  }
  return reference;
}

Iterable<Json> calls(Json message) =>
    (message['calls'] as List? ?? []).cast<Json>();
String arguments(Json call) => jsonEncode(call['arguments']);
