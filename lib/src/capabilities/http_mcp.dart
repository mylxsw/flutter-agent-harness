import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../runtime.dart';
import 'mcp_transport.dart';

class StreamableHttpMcpTransport extends McpTransport {
  final Uri endpoint;
  final Map<String, String> headers;
  final bool legacySse;
  final HttpClient _client = HttpClient();
  String? _session;
  Uri? _legacyPost;
  StreamSubscription<void>? _listener;
  Timer? _reconnect;
  int _retryMs = 50;
  static const _maxReconnects = 3;
  int _reconnectsLeft = _maxReconnects;
  DateTime? _probeOnListAfter;

  StreamableHttpMcpTransport(
    this.endpoint,
    this.headers, {
    this.legacySse = false,
  });

  Future<HttpClientRequest> _open(String method, Uri uri) async {
    final req = await _client.openUrl(method, uri);
    req.followRedirects = false;
    headers.forEach(req.headers.set);
    req.headers.set(
      'Accept',
      method == 'GET'
          ? 'text/event-stream'
          : 'application/json, text/event-stream',
    );
    if (_session != null) req.headers.set('Mcp-Session-Id', _session!);
    if (protocol != null) req.headers.set('MCP-Protocol-Version', protocol!);
    return req;
  }

  Future<HttpClientResponse> _post(Json message) async {
    final version = catalogVersion;
    final req = await _open('POST', _legacyPost ?? endpoint);
    // Opening an HTTP connection can yield to a catalog notification.
    if (message['method'] == 'tools/call' &&
        (closed || version != catalogVersion)) {
      dispatched = false;
      req.done.ignore();
      req.abort();
      throw ToolFailure('mcpRediscoveryRequired');
    }
    req.headers.contentType = ContentType.json;
    req.add(utf8.encode(jsonEncode(message)));
    return req.close();
  }

  Json _message(String data) {
    final value = jsonDecode(data);
    if (value is! Json) throw ToolFailure('mcpInvalidResponse');
    return value;
  }

  void _retryNotifications({Duration retryAfter = Duration.zero}) {
    if (closed) return;
    final backoff = Duration(milliseconds: _retryMs);
    final delay = retryAfter > backoff ? retryAfter : backoff;
    if (_reconnectsLeft == 0) {
      // Stop background GETs. A later catalog request can probe again while
      // ordinary POSTs continue to use the negotiated session.
      _probeOnListAfter = DateTime.now().add(delay);
      return;
    }
    _reconnectsLeft--;
    _reconnect = Timer(delay, () {
      if (!closed) {
        unawaited(
          _listen(
            legacy: false,
            reconnecting: true,
          ).catchError((Object _) => _retryNotifications()),
        );
      }
    });
    _retryMs = (_retryMs * 2).clamp(50, 5000);
  }

  Future<void> _listen({
    required bool legacy,
    bool reconnecting = false,
  }) async {
    final response = await (await _open('GET', endpoint)).close();
    if (closed ||
        response.statusCode != 200 ||
        response.headers.contentType?.mimeType != 'text/event-stream') {
      await response.listen(null).cancel();
      if (!closed &&
          !legacy &&
          const {
            HttpStatus.requestTimeout,
            HttpStatus.tooManyRequests,
          }.contains(response.statusCode)) {
        _retryNotifications(retryAfter: _retryAfter(response.headers));
        return;
      }
      if (closed ||
          !legacy && response.statusCode >= 400 && response.statusCode < 500) {
        return;
      }
      throw ToolFailure('mcpInvalidResponse');
    }
    final ready = Completer<void>();
    _reconnectsLeft = _maxReconnects;
    if (reconnecting) catalogVersion++;
    _listener = _events(response)
        .map<void>((event) {
          if (legacy && _legacyPost == null) {
            final uri = endpoint.resolve(event.data);
            if (event.type != 'endpoint' ||
                uri.origin != endpoint.origin ||
                uri.userInfo.isNotEmpty ||
                uri.hasFragment) {
              throw ToolFailure('mcpInvalidEndpoint');
            }
            _legacyPost = uri;
            ready.complete();
          } else if (event.type == 'message') {
            final message = _message(event.data);
            if (!legacy && !message.containsKey('method'))
              throw ToolFailure('mcpInvalidResponse');
            receive(message, utf8.encode(event.data).length);
            _retryMs = 50;
          }
        })
        .listen(
          null,
          cancelOnError: true,
          onError: (Object e) {
            if (!legacy && e is IOException) {
              _retryNotifications();
            } else {
              if (legacy && !ready.isCompleted) ready.completeError(e);
              disconnect(e);
            }
          },
          onDone: () {
            if (legacy) {
              if (!ready.isCompleted)
                ready.completeError(ToolFailure('mcpDisconnected'));
              disconnect();
            } else {
              _retryNotifications();
            }
          },
        );
    if (legacy) await ready.future;
  }

  @override
  Future<void> send(Json message) async {
    if (closed) throw ToolFailure('mcpDisconnected');
    final earliest = _probeOnListAfter;
    if (message['method'] == 'tools/list' &&
        earliest != null &&
        !DateTime.now().isBefore(earliest)) {
      _probeOnListAfter = null;
      _reconnectsLeft = _maxReconnects;
      _retryNotifications();
    }
    final init = message['method'] == 'initialize';
    if (init && legacySse) await _listen(legacy: true);
    var response = await _post(message);
    if (init && !legacySse && [400, 404, 405].contains(response.statusCode)) {
      await _boundedBody(response);
      await _listen(legacy: true);
      response = await _post(message);
    }
    if (response.statusCode == 404 && _session != null)
      throw ToolFailure('mcpDisconnected');
    if (response.statusCode < 200 || response.statusCode >= 300)
      throw ToolFailure('mcpHttpError');
    if (init && _legacyPost == null) {
      _session = response.headers.value('Mcp-Session-Id');
      if (_session != null && !RegExp(r'^[!-~]{1,1024}$').hasMatch(_session!))
        throw ToolFailure('mcpInvalidResponse');
    }
    if (response.statusCode == 202 ||
        !message.containsKey('method') ||
        !message.containsKey('id')) {
      if (_legacyPost == null &&
          message.containsKey('method') &&
          message.containsKey('id')) {
        throw ToolFailure('mcpInvalidResponse');
      }
      await _boundedBody(response);
      if (message['method'] == 'notifications/initialized' &&
          _legacyPost == null) {
        // The optional notification stream may not flush its headers until
        // the first event. POST exchanges can proceed independently.
        unawaited(_listen(legacy: false).catchError((Object _) {}));
      }
      return;
    }
    switch (response.headers.contentType?.mimeType) {
      case 'application/json':
        final bytes = await _boundedBody(response);
        receive(_message(utf8.decode(bytes)), bytes.length);
      case 'text/event-stream':
        await for (final event in _events(response)) {
          if (event.type != 'message') continue;
          final incoming = _message(event.data);
          receive(incoming, utf8.encode(event.data).length);
          if (!incoming.containsKey('method') &&
              incoming['id'] == message['id'])
            return;
        }
        throw ToolFailure('mcpDisconnected');
      default:
        throw ToolFailure('mcpInvalidResponse');
    }
  }

  @override
  Future<void> close() async {
    disconnect();
    _reconnect?.cancel();
    try {
      if (_session != null) {
        await (() async {
          final response = await (await _open('DELETE', endpoint)).close();
          await _boundedBody(response);
        })().timeout(const Duration(milliseconds: 500));
      }
    } catch (_) {
      // A server may already have expired this session.
    } finally {
      _client.close(force: true);
      await _listener?.cancel();
    }
  }
}

Duration _retryAfter(HttpHeaders headers) {
  final value = headers[HttpHeaders.retryAfterHeader]?.firstOrNull;
  if (value == null) return Duration.zero;
  final seconds = int.tryParse(value);
  if (seconds != null) return Duration(seconds: seconds.clamp(0, 0x7fffffff));
  try {
    return HttpDate.parse(value).difference(DateTime.now().toUtc());
  } on HttpException {
    return Duration.zero;
  }
}

Future<List<int>> _boundedBody(HttpClientResponse response) async {
  final bytes = <int>[];
  await for (final chunk in response) {
    if (bytes.length + chunk.length > mcpFrameLimit)
      throw ToolFailure('mcpMessageTooLarge');
    bytes.addAll(chunk);
  }
  return bytes;
}

Stream<({String type, String data})> _events(Stream<List<int>> stream) async* {
  var type = 'message', size = 0;
  final data = <String>[], line = <int>[];
  await for (final chunk in stream) {
    for (final byte in chunk) {
      if (++size > mcpFrameLimit) throw ToolFailure('mcpMessageTooLarge');
      if (byte != 10) {
        line.add(byte);
        continue;
      }
      if (line.isNotEmpty && line.last == 13) line.removeLast();
      final text = utf8.decode(line);
      line.clear();
      if (text.isEmpty) {
        if (data.isNotEmpty) yield (type: type, data: data.join('\n'));
        type = 'message';
        data.clear();
        size = 0;
      } else {
        final split = text.indexOf(':');
        final field = split < 0 ? text : text.substring(0, split);
        var value = split < 0 ? '' : text.substring(split + 1);
        if (value.startsWith(' ')) value = value.substring(1);
        if (field == 'event') type = value;
        if (field == 'data') data.add(value);
      }
    }
  }
}
