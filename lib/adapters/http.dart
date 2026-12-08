import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../external_agent.dart';
import '../runtime.dart' show Json;

/// Asynchronous keyed jobs. The server must atomically reserve each key,
/// return the same receipt for the same input, reject conflicts, and honor
/// DELETE tombstones even if PUT arrives later. GET has no execution effects.
final class HttpAgentAdapter extends ExternalAgentAdapter {
  HttpAgentAdapter({
    required this.endpoint,
    Map<String, String> headers = const {},
    this.timeout = const Duration(seconds: 10),
    this.messages = false,
  }) : _headers = Map.unmodifiable(headers) {
    if (endpoint.host.isEmpty ||
        endpoint.userInfo.isNotEmpty ||
        endpoint.hasQuery ||
        endpoint.hasFragment ||
        (endpoint.scheme != 'https' &&
            !(endpoint.scheme == 'http' &&
                const {
                  'localhost',
                  '127.0.0.1',
                  '::1',
                }.contains(endpoint.host))) ||
        timeout <= Duration.zero) {
      throw ArgumentError('Expected HTTPS or a loopback HTTP endpoint');
    }
  }

  final Uri endpoint;
  final Map<String, String> _headers;
  final Duration timeout;
  final bool messages;

  @override
  ExternalAgentCapabilities get capabilities => ExternalAgentCapabilities(
    ExternalAgentMode.poll,
    messages: messages,
    reconnect: true,
  );

  @override
  Future<ExternalReceipt> dispatch(ExternalDispatch request) async {
    await _call('PUT', request.key, data: {'prompt': request.prompt});
    return ExternalReceipt(request.key);
  }

  @override
  Future<ExternalReceipt?> recover(String key) async =>
      await _call('GET', key, missing: true) == null
      ? null
      : ExternalReceipt(key);

  @override
  Future<ExternalObservation> poll(ExternalReceipt receipt) async {
    final row = await _call('GET', receipt.id);
    return ExternalObservation.fromJson(row!);
  }

  @override
  Future<void> cancel(String key, ExternalReceipt? receipt) async {
    await _call('DELETE', key);
  }

  @override
  Future<void> sendMessage(ExternalReceipt receipt, String message) async {
    if (!messages) return super.sendMessage(receipt, message);
    await _call('POST', receipt.id, message: true, data: {'message': message});
  }

  Future<Json?> _call(
    String method,
    String key, {
    Json? data,
    bool missing = false,
    bool message = false,
  }) async {
    if (key.isEmpty || key == '.' || key == '..') {
      throw ArgumentError('Invalid HTTP job key');
    }
    final uri = endpoint.replace(
      pathSegments: [
        ...endpoint.pathSegments.where((segment) => segment.isNotEmpty),
        key,
        if (message) 'messages',
      ],
    );
    final client = HttpClient();
    try {
      return await (() async {
        final request = await client.openUrl(method, uri);
        request.followRedirects = false;
        _headers.forEach(request.headers.set);
        request.headers.set(HttpHeaders.acceptHeader, 'application/json');
        if (data != null) {
          request.headers.contentType = ContentType.json;
          request.add(utf8.encode(jsonEncode(data)));
        }
        final response = await request.close();
        final code = response.statusCode;
        if (missing && code == HttpStatus.notFound) return null;
        if (code < 200 || code >= 300) {
          throw HttpException('External agent HTTP status $code');
        }
        final bytes = BytesBuilder(copy: false);
        await for (final chunk in response) {
          if (bytes.length + chunk.length > 1024 * 1024) {
            throw const FormatException('External agent response too large');
          }
          bytes.add(chunk);
        }
        if (method != 'GET') return const <String, dynamic>{};
        final body = jsonDecode(utf8.decode(bytes.takeBytes()));
        if (body is! Json) {
          throw const FormatException('Expected external job object');
        }
        return body;
      })().timeout(timeout);
    } finally {
      client.close(force: true);
    }
  }
}
