import 'dart:convert';
import 'runtime.dart';

typedef Emit = void Function(String type, Json data);

class ModelError implements Exception {
  final String kind;
  final Duration? retryAfter;
  final int? httpStatus;
  const ModelError(this.kind, {this.retryAfter, this.httpStatus});
  bool get retryable => [
    'rateLimited',
    'transient',
    'overloaded',
    'truncatedStream',
    'timeout',
    'stalled',
  ].contains(kind);
  Json toJson() => {
    'kind': kind,
    if (httpStatus != null) 'httpStatus': httpStatus,
    if (retryAfter != null) 'retryAfterMs': retryAfter!.inMilliseconds,
  };
  @override
  String toString() => kind;
}

abstract interface class ModelClient {
  String get adapter;
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  );
}

sealed class ModelDelta {
  const ModelDelta();
}

class TextDelta extends ModelDelta {
  final String text;
  TextDelta(this.text);
}

class CallFragment extends ModelDelta {
  final int index;
  final String? name, id;
  final String arguments;
  CallFragment(this.index, this.arguments, {this.name, this.id});
}

class UsageReported extends ModelDelta {
  final Json usage;
  UsageReported(this.usage);
}

class AttemptCompleted extends ModelDelta {
  final String reason, raw;
  final Object? continuation;
  AttemptCompleted(this.reason, this.raw, {this.continuation});
}

class _Call {
  final String name;
  final String? id;
  final arguments = StringBuffer();
  _Call(this.name, this.id);
}

class ResponseAssembler {
  final text = StringBuffer();
  final _calls = <int, _Call>{};
  final usage = <String, dynamic>{};
  AttemptCompleted? terminal;
  void add(ModelDelta event) {
    if (terminal != null)
      throw FormatException('Unexpected data after terminal event');
    switch (event) {
      case TextDelta():
        text.write(event.text);
      case CallFragment():
        if (event.name != null && _calls.containsKey(event.index))
          throw FormatException('Duplicate tool call');
        final call = _calls[event.index] ??= _Call(
          event.name ?? (throw FormatException('Missing tool name')),
          event.id,
        );
        call.arguments.write(event.arguments);
      case UsageReported():
        usage.addAll(event.usage);
      case AttemptCompleted():
        terminal = event;
    }
  }

  Reply finish() {
    final end = terminal ?? (throw const ModelError('truncatedStream'));
    if (!['endTurn', 'toolUse'].contains(end.reason))
      return Reply.incomplete(end.reason);
    if (_calls.isEmpty) {
      if (end.reason == 'toolUse' || text.isEmpty)
        throw const ModelError('emptyResponse');
      return Reply.answer(text.toString());
    }
    final indices = _calls.keys.toList()..sort();
    final requests = <RequestedTool>[];
    for (final index in indices) {
      final call = _calls[index]!;
      final arguments = jsonDecode(call.arguments.toString());
      if (arguments is! Json)
        throw FormatException('Expected tool argument object');
      requests.add(RequestedTool(call.name, arguments, providerId: call.id));
    }
    return Reply.calls(requests);
  }
}
