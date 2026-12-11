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

  Future<void> close() => Future.wait(_clients.map((client) => client.close()));

  Future<void> attach(HttpResponse response, int? after) async {
    response.headers
      ..contentType = ContentType('text', 'event-stream', charset: 'utf-8')
      ..chunkedTransferEncoding = false
      ..set(HttpHeaders.cacheControlHeader, 'no-store');
    response.persistentConnection = false;
    response.bufferOutput = false;
    // An open HttpResponse can swallow write errors when its peer goes away.
    // Own the socket so a terminal disconnect ends the subscription at EOF.
    final sink = _EventSink(response.detachSocket());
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
  _EventSink(this._socket) {
    heartbeat = Timer.periodic(
      const Duration(seconds: 10),
      (_) => _enqueue(': heartbeat\n\n'),
    );
  }

  final Future<Socket> _socket;
  final _queue = Queue<String>();
  late final Timer heartbeat;
  bool _writing = false;
  bool _closed = false;
  int _bytes = 0;

  Future<void> get done async {
    try {
      final socket = await _socket;
      await Future.any([socket.drain<void>(), socket.done]);
    } on IOException {
      // The terminal detached.
    } finally {
      await close();
    }
  }

  void add(_EventFrame frame) => _enqueue(frame.wire);

  void _enqueue(String frame) {
    if (_closed) return;
    _queue.add(frame);
    _bytes += frame.length;
    if (_bytes > 16 * 1024 * 1024) {
      unawaited(close());
    } else if (!_writing) {
      unawaited(_flush());
    }
  }

  Future<void> _flush() async {
    _writing = true;
    try {
      final socket = await _socket;
      while (_queue.isNotEmpty && !_closed) {
        final frame = _queue.removeFirst();
        _bytes -= frame.length;
        socket.write(frame);
        await socket.flush().timeout(const Duration(seconds: 30));
      }
    } on Exception {
      await close();
    } finally {
      _writing = false;
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    heartbeat.cancel();
    _queue.clear();
    try {
      (await _socket).destroy();
    } on IOException {
      // The terminal detached.
    }
  }
}
