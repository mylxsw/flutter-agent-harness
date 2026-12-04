import 'dart:async';
import 'dart:math';

typedef Json = Map<String, dynamic>;
typedef Model =
    Future<Reply> Function(List<Json> history, Map<String, Json> schemas);
// Snapshots separate model-owned input from pending approvals and journal data.
dynamic _freeze(dynamic value) {
  if (value is Map<String, dynamic>)
    return Map<String, dynamic>.unmodifiable(
      value.map((key, item) => MapEntry(key, _freeze(item))),
    );
  if (value is List) return List.unmodifiable(value.map(_freeze));
  if (value == null || value is String || value is num || value is bool)
    return value;
  throw ArgumentError('Expected a JSON value');
}

String newId() {
  final random = Random.secure();
  return List.generate(
    16,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

class RequestedTool {
  final String name;
  final Json arguments;
  final String? providerId;
  RequestedTool(this.name, this.arguments, {this.providerId});
}

class Reply {
  final String kind, text;
  final List<RequestedTool> calls;
  Reply.answer(this.text) : kind = 'answer', calls = const [];
  Reply.incomplete(this.text) : kind = 'incomplete', calls = const [];
  Reply.call(String name, Json arguments, {String? providerId})
    : this.calls([RequestedTool(name, arguments, providerId: providerId)]);
  Reply.calls(List<RequestedTool> requests)
    : kind = 'call',
      text = requests.map((r) => r.name).join(', '),
      calls = List.unmodifiable(requests) {
    if (calls.isEmpty)
      throw FormatException('Expected at least one tool request');
  }
  Json get arguments => calls.isEmpty ? {} : calls.single.arguments;
  String? get providerId => calls.isEmpty ? null : calls.single.providerId;
}

class Cancellation {
  final _signal = Completer<void>();
  void cancel() {
    if (!_signal.isCompleted) _signal.complete();
  }

  bool get cancelled => _signal.isCompleted;
  Future<void> get signal => _signal.future;
}

class Conflict implements Exception {}

class Tool {
  final Json Function(Json) execute;
  final Json schema;
  final String Function(Json)? diff;
  final void Function(Json)? validate;
  Tool(this.execute, {this.schema = const {}, this.diff, this.validate});
}

abstract interface class EventLog {
  String get sessionId;
  int get length;
  void append(Json event);
}

class MemoryLog implements EventLog {
  @override
  final String sessionId = newId();
  final events = <Json>[];
  @override
  int get length => events.length;
  @override
  void append(Json event) => events.add(event);
}

class Run {
  final List<Json> history;
  final String? requestId;
  final void Function(Json)? beforeEffect, afterEffect;
  final EventLog log;
  final Model model;
  final int? maxTurns;
  final Map<String, Tool> _tools;
  final String? parentRunId;
  late final Map<String, Json> _schemas = Map.unmodifiable(
    _tools.map((name, tool) => MapEntry(name, _freeze(tool.schema) as Json)),
  );
  final void Function(Json)? observe;
  final Cancellation cancellation;
  final Future<bool> Function(Json)? approve;
  Run({
    Cancellation? cancellation,
    this.requestId,
    this.history = const [],
    this.beforeEffect,
    this.afterEffect,
    this.approve,
    required this.log,
    required this.model,
    Map<String, Tool> tools = const {},
    this.maxTurns,
    this.parentRunId,
    this.observe,
  }) : cancellation = cancellation ?? Cancellation(),
       _tools = Map.unmodifiable(tools) {
    if (maxTurns != null && maxTurns! < 1)
      throw ArgumentError.value(maxTurns, 'maxTurns', 'Must be positive');
  }
  Future<String> execute(String message, {String? runId}) async {
    runId ??= newId();
    void emit(String type, [Json data = const {}]) {
      final event = {
        'schemaVersion': 1,
        if (parentRunId != null) 'parentRunId': parentRunId,
        'sessionId': log.sessionId,
        'runId': runId,
        'sequence': log.length + 1,
        'type': type,
        ...data,
      };
      log.append(event);
      observe?.call(event);
    }

    String finish(String status, [Json details = const {}]) {
      emit('runFinished', {'status': status, ...details});
      return status;
    }

    final history = <Json>[
      ...this.history,
      {'role': 'user', 'text': message},
    ];
    emit('runStarted', {
      'message': message,
      if (requestId != null) 'requestId': requestId,
    });
    for (var turn = 0; maxTurns == null || turn < maxTurns!; turn++) {
      if (cancellation.cancelled) return finish('cancelled');
      emit('modelRequested');
      late Reply reply;
      try {
        final response = await Future.any<Reply?>([
          model(List.unmodifiable(history), _schemas),
          cancellation.signal.then((_) => null),
        ]);
        if (response == null) return finish('cancelled');
        reply = response;
      } catch (e) {
        return finish('failed', {'reason': e.toString()});
      }
      emit('modelResponded', {'kind': reply.kind, 'text': reply.text});
      if (cancellation.cancelled) return finish('cancelled');
      if (reply.kind == 'answer')
        return finish('completed', {'answer': reply.text});
      if (reply.kind == 'incomplete')
        return finish('incomplete', {'reason': reply.text});
      final calls = <Json>[
        for (final request in reply.calls)
          {
            'toolCallId': newId(),
            'name': request.name,
            'arguments': _freeze(request.arguments),
            'providerId': request.providerId,
          },
      ];
      history.add({
        'role': 'assistant',
        if (calls.length == 1) ...calls.first,
        'calls': calls,
      });
      for (final call in calls) {
        final arguments = call['arguments'] as Json;
        emit('toolProposed', call);
        final tool = _tools[call['name']];
        Json result = {'status': 'unavailable'};
        if (tool != null) {
          try {
            var allowed = true;
            if (tool.diff != null) {
              final request = {
                ...call,
                'runId': runId,
                'diff': tool.diff!(arguments),
              };
              emit('approvalRequested', request);
              allowed = await Future.any([
                approve?.call(request) ?? Future.value(false),
                cancellation.signal.then((_) => false),
              ]);
              if (!cancellation.cancelled)
                emit('approvalDecided', {...call, 'approved': allowed});
            }
            if (cancellation.cancelled) {
              result = {'status': 'cancelled'};
            } else if (!allowed) {
              result = {'status': 'denied'};
            } else {
              tool.validate?.call(arguments);
              if (tool.diff != null) beforeEffect?.call(call);
              if (cancellation.cancelled) {
                result = {'status': 'cancelled'};
              } else {
                emit('toolStarted', call);
                result = tool.execute(arguments);
                if (tool.diff != null) afterEffect?.call(call);
              }
            }
          } on Conflict {
            result = {'status': 'conflict'};
          } catch (e) {
            result = {'status': 'rejected', 'reason': e.toString()};
          }
        }
        emit('toolFinished', {...call, 'result': result});
        if (cancellation.cancelled) return finish('cancelled');
        history.add({'role': 'tool', ...call, 'result': result});
      }
    }
    return finish('incomplete', {'reason': 'Turn limit reached'});
  }
}
