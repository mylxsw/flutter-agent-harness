import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'http_transport.dart';
import 'runtime.dart';
import 'model.dart';

Transport ioTransport(
  String base, {
  Duration idle = const Duration(minutes: 2),
}) {
  final uri = Uri.parse(base);
  if (uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      !(uri.scheme == 'https' ||
          uri.scheme == 'http' &&
              (uri.host == 'localhost' ||
                  (InternetAddress.tryParse(uri.host)?.isLoopback ?? false))))
    throw FormatException('Expected HTTPS base URL or loopback HTTP');
  final prefix = uri.replace(
    path: '${uri.path.replaceFirst(RegExp(r'/+$'), '')}/',
  );
  return (path, headers, body, streaming, cancel) async* {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 30);
    final done = Completer<void>();
    Future.any([
      cancel.signal,
      done.future,
    ]).then((_) => client.close(force: true));
    try {
      if (cancel.cancelled) throw StateError('cancelled');
      final req = await client.postUrl(
        prefix.resolveUri(endpointReference(path)),
      );
      req.followRedirects = false;
      headers.forEach(req.headers.set);
      req.headers.contentType = ContentType.json;
      req.headers.set(
        'accept',
        streaming ? 'text/event-stream' : 'application/json',
      );
      final bytes = utf8.encode(jsonEncode(body));
      if (cancel.cancelled) throw StateError('cancelled');
      req.add(bytes);
      final res = await req.close().timeout(const Duration(minutes: 2));
      if (res.statusCode != 200) {
        final header = res.headers.value('retry-after');
        Duration? delay;
        if (header != null) {
          final seconds = int.tryParse(header);
          if (seconds != null)
            delay = Duration(seconds: seconds);
          else {
            try {
              delay = HttpDate.parse(header).difference(DateTime.now().toUtc());
            } on FormatException {
              /* Ignore malformed retry hints. */
            }
          }
        }
        final bytes = <int>[];
        Object? payload;
        await for (final chunk in res.timeout(idle)) {
          if (bytes.length + chunk.length > 65536) break;
          bytes.addAll(chunk);
        }
        try {
          final body = jsonDecode(utf8.decode(bytes));
          if (body is Map) payload = body['error'];
        } on FormatException {
          // Keep the HTTP disposition for non-JSON error pages.
        }
        throw HttpStatusError(
          switch (res.statusCode) {
            429 => 'rateLimited',
            529 => 'overloaded',
            500 || 502 || 503 || 504 => 'transient',
            401 => 'authentication',
            403 => 'permission',
            404 => 'notFound',
            408 => 'timeout',
            413 => 'contextOverflow',
            _ => 'invalidRequest',
          },
          payload,
          httpStatus: res.statusCode,
          retryAfter: delay,
        );
      }
      final data = utf8.decoder.bind(
        res.timeout(
          streaming ? idle : const Duration(minutes: 2),
          onTimeout: (sink) {
            sink.addError(ModelError(streaming ? 'stalled' : 'timeout'));
            sink.close();
          },
        ),
      );
      if (!streaming) {
        yield jsonDecode(await data.join()) as Json;
        return;
      }
      final lines = <String>[];
      await for (final line in const LineSplitter().bind(data)) {
        if (line.startsWith('data:')) lines.add(line.substring(5).trimLeft());
        if (line.isEmpty && lines.isNotEmpty) {
          final payload = lines.join('\n');
          lines.clear();
          if (payload == '[DONE]') break;
          yield jsonDecode(payload) as Json;
        }
      }
    } on TimeoutException {
      throw const ModelError('timeout');
    } on SocketException {
      throw ModelError(cancel.cancelled ? 'cancelled' : 'transient');
    } on HttpException {
      throw ModelError(cancel.cancelled ? 'cancelled' : 'transient');
    } finally {
      done.complete();
      client.close(force: true);
    }
  };
}
