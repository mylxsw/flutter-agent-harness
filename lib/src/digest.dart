import 'dart:convert';
import 'package:crypto/crypto.dart';
import '../runtime.dart' show Json;

String digest(Json value) {
  dynamic sorted(dynamic v) {
    if (v is List) return v.map(sorted).toList();
    if (v is Map)
      return {for (final k in (v.keys.toList()..sort())) k: sorted(v[k])};
    return v;
  }

  return sha256.convert(utf8.encode(jsonEncode(sorted(value)))).toString();
}
