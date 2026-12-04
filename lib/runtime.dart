import 'dart:async';
import 'dart:math';

typedef Json = Map<String, dynamic>;
typedef Model =
    Future<Reply> Function(List<Json> history, Map<String, Tool> tools);
String newId() {
  final random = Random.secure();
  return List.generate(
    16,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

class Reply {
  final String kind, text;
  final Json arguments;
  final String? providerId;
  Reply.answer(this.text) : kind = 'answer', arguments = {}, providerId = null;
  Reply.incomplete(this.text)
    : kind = 'incomplete',
      arguments = {},
      providerId = null;
  Reply.call(this.text, this.arguments, {this.providerId}) : kind = 'call';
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
  final EventLog log;
  final Model model;
  final int maxTurns;
  final Map<String, Tool> tools;
  final void Function(Json)? observe;
  final Cancellation cancellation;
  final Future<bool> Function(Json)? approve;
  Run({
    Cancellation? cancellation,
    this.approve,
    required this.log,
    required this.model,
    Map<String, Tool> tools = const {},
    this.maxTurns = 20,
    this.observe,
  }) : cancellation = cancellation ?? Cancellation(),
       tools = Map.unmodifiable(tools);
  Future<String> execute(String message) async {
    final runId = newId();
    void emit(String type, [Json data = const {}]) {
      final event = {
        'schemaVersion': 1,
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
      {'role': 'user', 'text': message},
    ];
    emit('runStarted', {'message': message});
    for (var turn = 0; turn < maxTurns; turn++) {
      if (cancellation.cancelled) return finish('cancelled');
      emit('modelRequested');
      late Reply reply;
      try {
        reply = await model(List.unmodifiable(history), tools);
      } catch (e) {
        return finish('failed', {'reason': e.toString()});
      }
      emit('modelResponded', {'kind': reply.kind, 'text': reply.text});
      if (cancellation.cancelled) return finish('cancelled');
      if (reply.kind == 'answer')
        return finish('completed', {'answer': reply.text});
      if (reply.kind == 'incomplete')
        return finish('incomplete', {'reason': reply.text});
      final call = {
        'toolCallId': newId(),
        'name': reply.text,
        'arguments': reply.arguments,
        'providerId': reply.providerId,
      };
      history.add({'role': 'assistant', ...call});
      emit('toolProposed', call);
      final tool = tools[reply.text];
      Json result = {'status': 'unavailable'};
      if (tool != null) {
        try {
          var allowed = true;
          if (tool.diff != null) {
            final request = {
              ...call,
              'runId': runId,
              'diff': tool.diff!(reply.arguments),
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
            tool.validate?.call(reply.arguments);
            emit('toolStarted', call);
            result = tool.execute(reply.arguments);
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
    return finish('incomplete', {'reason': 'Turn limit reached'});
  }
}
