import 'dart:math' as math;

final _credentialName = RegExp(
  r'password|passwd|passphrase|secret|token|credential|apikey|accesskey|'
  r'authorization|authentication|cookie|privatekey|sessionid|signature',
);
final _credentialText = RegExp(
  r'(?:^\s*|\b(?:proxy-)?authorization\s*:\s*)(?:bearer|basic)\s+\S+'
  r'|^\s*(?:authorization|proxy-authorization|x-api-key|x-auth-token|cookie|set-cookie)\s*:'
  r'|://[^/\s@]+:[^/\s@]+@'
  r'|[?&](?:access_token|api_key|password|secret|signature)=',
  caseSensitive: false,
);

String normalizedCredentialName(String name) =>
    name.toLowerCase().replaceAll(RegExp('[^a-z0-9]'), '');

bool isCredentialName(String name) {
  final normalized = normalizedCredentialName(name);
  return _credentialName.hasMatch(normalized) ||
      const {
        'auth',
        'pwd',
        'pin',
        'passcode',
        'key',
        'ssn',
        'cvv',
      }.contains(normalized);
}

bool isCredentialPair(Map value) => value.entries.any(
  (entry) =>
      entry.key is String &&
      const {
        'name',
        'key',
        'header',
        'headername',
      }.contains(normalizedCredentialName(entry.key as String)) &&
      entry.value is String &&
      isCredentialName(entry.value as String),
);

bool isCredentialPairValue(String key) => const {
  'value',
  'values',
  'headervalue',
  'headervalues',
}.contains(normalizedCredentialName(key));

final _pairName = RegExp(r'^[A-Za-z_][A-Za-z0-9_-]*$');
bool isCredentialTuple(List value) =>
    value.length > 1 &&
    value.first is String &&
    _pairName.hasMatch(value.first as String) &&
    isCredentialName(value.first as String);

bool isCredentialText(String text) => _credentialText.hasMatch(text);

const redactedCredential = '[redacted]';

/// Copies a payload and masks fields that are recognizable as credentials.
Object? redactCredentialPayload(
  Object? value, {
  bool Function(String)? known,
  bool Function(Object?)? knownScalar,
  void Function(String)? found,
}) {
  void collect(Object? data) {
    if (data is String && data.isNotEmpty) {
      found?.call(data);
    } else if (data is num) {
      found?.call(data.toString());
    } else if (data is Map) {
      for (final child in data.values) {
        collect(child);
      }
    } else if (data is List) {
      for (final child in data) {
        collect(child);
      }
    }
  }

  Object? hide(Object? data) {
    collect(data);
    return redactedCredential;
  }

  Object? visit(Object? data) {
    if (data is Map<String, dynamic>) {
      final pair = isCredentialPair(data);
      return {
        for (final entry in data.entries)
          if (known?.call(entry.key) == true)
            '[redacted name]': hide(entry.value)
          else
            entry.key:
                isCredentialName(entry.key) ||
                    (pair && isCredentialPairValue(entry.key))
                ? hide(entry.value)
                : visit(entry.value),
      };
    }
    if (data is List) {
      final pair = isCredentialTuple(data);
      return [
        for (final (index, child) in data.indexed)
          if (pair && index > 0) hide(child) else visit(child),
      ];
    }
    if (knownScalar?.call(data) == true ||
        (data is String && isCredentialText(data)) ||
        ((data is String || data is num || data is bool) &&
            known?.call(data.toString()) == true)) {
      return hide(data);
    }
    return data;
  }

  return visit(value);
}

String maskKnownCredentials(String value, Iterable<String> credentials) {
  final matches =
      credentials
          .where((secret) => secret.isNotEmpty && value.contains(secret))
          .toSet()
          .toList()
        ..sort((a, b) => b.length.compareTo(a.length));
  if (matches.isEmpty) return value;
  return value.replaceAll(
    RegExp(matches.map(RegExp.escape).join('|')),
    redactedCredential,
  );
}

/// A credential can be echoed by a server as a JSON scalar rather than a string.
bool matchesCredentialScalar(Object? value, Iterable<String> credentials) =>
    switch (value) {
      num number => credentials.any((secret) => num.tryParse(secret) == number),
      bool flag => credentials.contains(flag.toString()),
      null => credentials.contains('null'),
      _ => false,
    };

/// Holds an incomplete credential across chunk boundaries.
class StreamRedactor {
  final List<String> secrets;
  String _tail = '';
  StreamRedactor(Iterable<String> values)
    : secrets = values.where((s) => s.isNotEmpty).toList()
        ..sort((a, b) => b.length.compareTo(a.length));
  String add(String chunk) {
    var text = _tail + chunk;
    for (final secret in secrets) {
      text = text.replaceAll(secret, redactedCredential);
    }
    var boundary = text.length;
    for (final secret in secrets) {
      for (var n = math.min(secret.length - 1, text.length); n > 0; n--) {
        if (text.endsWith(secret.substring(0, n))) {
          boundary = math.min(boundary, text.length - n);
          break;
        }
      }
    }
    _tail = text.substring(boundary);
    return text.substring(0, boundary);
  }

  String flush() {
    final text = _tail;
    _tail = '';
    return text;
  }
}
