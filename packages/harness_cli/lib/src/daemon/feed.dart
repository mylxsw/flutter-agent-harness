import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/runtime.dart' show Json;

/// A short replay window for a live turn. Durable history stays in the session
/// journal. Keep the open prompt separately so reconnects can always answer it.
final class EventFeed {
  EventFeed({int Function()? nextCursor})
    : _nextCursor = nextCursor,
      cursor = nextCursor?.call() ?? 0;

  final int Function()? _nextCursor;
  final _history = Queue<_EventFrame>();
  final _clients = <_EventSink>{};
  int cursor;
  int _historyBytes = 0;
  String? requestId;
  Json? prompt, externalIntervention, sandbox;
  void Function()? onEmpty;
  bool get attached => _clients.isNotEmpty;

  void send(String kind, [Json fields = const {}]) {
    cursor = _nextCursor?.call() ?? cursor + 1;
    final event = {'kind': kind, 'cursor': cursor, ...fields};
    final frame = _EventFrame(event);
    _history.add(frame);
    _historyBytes += frame.wire.length;
    while (_history.length > 256 || _historyBytes > 8 * 1024 * 1024) {
      _historyBytes -= _history.removeFirst().wire.length;
    }
    for (final client in _clients) {
      client.add(frame);
    }
  }

  void clearHistory() {
    _history.clear();
    _historyBytes = 0;
    prompt = null;
  }

  Future<void> attach(HttpResponse response, int? after) async {
    response.headers
      ..contentType = ContentType('text', 'event-stream', charset: 'utf-8')
      ..set(HttpHeaders.cacheControlHeader, 'no-store');
    response.bufferOutput = false;
    final sink = _EventSink(response);
    _clients.add(sink);
    try {
      for (final event in _history) {
        // Reconnect takes the current prompt and sandbox state from ready.
        if (event.cursor > (after ?? 0) &&
            !const {
              'approval',
              'question',
              'dismiss',
              'externalIntervention',
              'sandbox',
            }.contains(event.kind)) {
          sink.add(event);
        }
      }
      sink.add(
        _EventFrame({
          'kind': 'ready',
          'cursor': cursor,
          'prompt': prompt,
          'requestId': requestId,
          if (sandbox != null) 'sandbox': sandbox,
          if (externalIntervention != null)
            'externalIntervention': externalIntervention,
        }),
      );
      await sink.done;
    } finally {
      _clients.remove(sink);
      if (_clients.isEmpty) onEmpty?.call();
    }
  }
}

final class _EventFrame {
  _EventFrame(Json event)
    : kind = event['kind'] as String,
      cursor = event['cursor'] as int,
      wire = "id: ${event['cursor']}\ndata: ${jsonEncode(event)}\n\n";

  final String kind, wire;
  final int cursor;
}

final class _EventSink {
  _EventSink(this.response) {
    heartbeat = Timer.periodic(
      const Duration(seconds: 10),
      (_) => _enqueue(': heartbeat\n\n'),
    );
  }

  final HttpResponse response;
  final _queue = Queue<String>();
  late final Timer heartbeat;
  bool _writing = false;
  bool _closed = false;
  int _bytes = 0;

  Future<void> get done async {
    try {
      await response.done;
    } on IOException {
      // The terminal detached.
    } finally {
      _closed = true;
      heartbeat.cancel();
    }
  }

  void add(_EventFrame frame) => _enqueue(frame.wire);

  void _enqueue(String frame) {
    if (_closed) return;
    _queue.add(frame);
    _bytes += frame.length;
    if (_bytes > 16 * 1024 * 1024) {
      _closed = true;
      _queue.clear();
      unawaited(_close());
    } else if (!_writing) {
      unawaited(_flush());
    }
  }

  Future<void> _flush() async {
    _writing = true;
    try {
      while (_queue.isNotEmpty && !_closed) {
        final frame = _queue.removeFirst();
        _bytes -= frame.length;
        response.write(frame);
        await response.flush().timeout(const Duration(seconds: 30));
      }
    } on Exception {
      _closed = true;
      await _close();
    } finally {
      _writing = false;
    }
  }

  Future<void> _close() async {
    try {
      await response.close();
    } on IOException {
      // The terminal detached.
    }
  }
}
