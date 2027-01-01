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
  multiLine: true,
);

// Preserve prose around credentials in display text. Structured data still
// uses redactCredentialPayload, which can mask an entire sensitive value.
final _inlineCredential = RegExp(
  r'((?:^[ \t]*|\b(?:proxy-)?authorization[ \t]*:[ \t]*)(?:bearer|basic)[ \t]+)\S+'
  r'|(^[ \t]*(?:authorization|proxy-authorization|x-api-key|x-auth-token|cookie|set-cookie)[ \t]*:[ \t]*)[^\r\n]+'
  r'|(://)[^/\s@]+:[^/\s@]+(?=@)'
  r'''|([?&](?:access_token|api_key|password|secret|signature)=)[^&#\s"'<>]+''',
  caseSensitive: false,
  multiLine: true,
);

String redactCredentialText(String text) => text.replaceAllMapped(
  _inlineCredential,
  (match) =>
      '${match[1] ?? match[2] ?? match[3] ?? match[4]}$redactedCredential',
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

/// A provider can repeat a header value without its accompanying prose.
Iterable<String> credentialValuesInText(String text) sync* {
  for (final match in _inlineCredential.allMatches(text)) {
    final prefix = match[1] ?? match[2] ?? match[3] ?? match[4]!;
    final value = match[0]!.substring(prefix.length).trim();
    if (value.isNotEmpty) yield value;
  }
}

const redactedCredential = '[redacted]';

/// Copies a payload and masks fields that are recognizable as credentials.
Object? redactCredentialPayload(
  Object? value, {
  bool Function(String)? known,
  bool Function(Object?)? knownScalar,
  void Function(String)? found,
  void Function()? onRedacted,
}) {
  final learned = <String>{};
  final removed = <String>{};

  void collect(Object? data, Set<String> values) {
    if (data is String && data.isNotEmpty) {
      // An earlier field can echo only the credential embedded in a URL
      // or header, without the surrounding text.
      values.add(data);
      values.addAll(credentialValuesInText(data));
    } else if (data is num) {
      values.add(data.toString());
    } else if (data is Map) {
      for (final child in data.values) {
        collect(child, values);
      }
    } else if (data is List) {
      for (final child in data) {
        collect(child, values);
      }
    }
  }

  bool sensitiveField(String key, bool pair) =>
      isCredentialName(key) || pair && isCredentialPairValue(key);

  bool sensitiveScalar(Object? data) =>
      knownScalar?.call(data) == true ||
      data is String && isCredentialText(data) ||
      (data is String || data is num || data is bool) &&
          known?.call(data.toString()) == true;

  // Discover values before masking so forward references and numeric
  // equivalents are treated the same in either field order.
  void learn(Object? data) {
    if (data is Map<String, dynamic>) {
      final pair = isCredentialPair(data);
      for (final entry in data.entries) {
        if (isCredentialText(entry.key)) collect(entry.key, learned);
        if (sensitiveField(entry.key, pair) || known?.call(entry.key) == true) {
          collect(entry.value, learned);
        } else {
          learn(entry.value);
        }
      }
    } else if (data is List) {
      final pair = isCredentialTuple(data);
      for (final (index, child) in data.indexed) {
        if (pair && index > 0) {
          collect(child, learned);
        } else {
          learn(child);
        }
      }
    } else if (sensitiveScalar(data)) {
      collect(data, learned);
    }
  }

  bool knownText(String value) =>
      known?.call(value) == true || learned.any(value.contains);

  Object? hide(Object? data) {
    onRedacted?.call();
    collect(data, removed);
    return redactedCredential;
  }

  Object? visit(Object? data) {
    if (data is Map<String, dynamic>) {
      final pair = isCredentialPair(data);
      return {
        for (final entry in data.entries)
          if (knownText(entry.key))
            '[redacted name]': hide(entry.value)
          else
            entry.key: sensitiveField(entry.key, pair)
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
    if (sensitiveScalar(data) ||
        data is String && learned.any(data.contains) ||
        matchesCredentialScalar(data, learned)) {
      return hide(data);
    }
    return data;
  }

  learn(value);
  final result = visit(value);
  if (found != null) {
    for (final credential in removed) {
      found(credential);
    }
  }
  return result;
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
