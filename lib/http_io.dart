import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'http_transport.dart';
import 'runtime.dart';

Transport ioTransport(String base) {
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
        Uri.parse('${base.replaceFirst(RegExp(r'/+$'), '')}/$path'),
      );
      req.followRedirects = false;
      headers.forEach(req.headers.set);
      req.headers.contentType = ContentType.json;
      req.headers.set(
        'accept',
        streaming ? 'text/event-stream' : 'application/json',
      );
      req.add(utf8.encode(jsonEncode(body)));
      final res = await req.close().timeout(const Duration(minutes: 2));
      if (res.statusCode != 200)
        throw HttpException(switch (res.statusCode) {
          429 => 'rateLimited',
          401 => 'authentication',
          403 => 'permission',
          _ => 'Provider HTTP ${res.statusCode}',
        });
      final data = utf8.decoder.bind(res.timeout(const Duration(minutes: 2)));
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
    } finally {
      done.complete();
      client.close(force: true);
    }
  };
}
