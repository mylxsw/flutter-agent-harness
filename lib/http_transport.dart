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

abstract class WireClient implements ModelClient, StreamingMode {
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
  ) => decode(
    transport(path, headers, request(history, schemas), streaming, cancel),
  );
}

Iterable<Json> calls(Json message) =>
    (message['calls'] as List? ?? []).cast<Json>();
String arguments(Json call) => jsonEncode(call['arguments']);
