import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/questions.dart';
import 'providers.dart';

int? integerOption(
  Map<String, String> options,
  String name, {
  int minimum = 1,
}) {
  final raw = options[name];
  if (raw == null) return null;
  final value = int.tryParse(raw);
  if (value == null || value < minimum)
    throw FormatException('Expected $name >= $minimum');
  return value;
}

DateTime? deadlineOption(Map<String, String> options) {
  if (options['--deadline'] != null) {
    final value = DateTime.parse(options['--deadline']!);
    if (!value.isUtc)
      throw FormatException('Use an absolute deadline with a timezone');
    return value;
  }
  final raw = options['--time-limit'] ?? options['--extend'];
  if (raw == null) return null;
  return wallClock().add(parseDuration(raw));
}

Duration parseDuration(String raw) {
  final m = RegExp(r'^(\d+)(ms|s|m|h)$').firstMatch(raw);
  if (m == null || int.parse(m[1]!) <= 0)
    throw FormatException('Expected a positive duration in ms, s, m or h');
  return Duration(
    milliseconds:
        int.parse(m[1]!) *
        switch (m[2]) {
          'h' => 3600000,
          'm' => 60000,
          's' => 1000,
          _ => 1,
        },
  );
}

int? micros(String? raw) {
  if (raw == null) return null;
  final value = double.parse(raw);
  if (!value.isFinite || value <= 0)
    throw FormatException('Expected positive cost');
  return (value * 1000000).round();
}

Json? pricesFor(Map<String, String> options) {
  final file = options['--price-table'];
  if (file == null) {
    if (options.containsKey('--cost-budget') || options.containsKey('--cost'))
      throw FormatException('Supply --price-table');
    return null;
  }
  final table = jsonDecode(File(file).readAsStringSync());
  final entry = providers[options['--provider']];
  final key = entry == null
      ? 'scripted/scripted-stream'
      : '${entry.$1.toLowerCase()}/${Platform.environment['${entry.$1}_MODEL'] ?? entry.$3}';
  final price = table['prices']?[key];
  if (table['schemaVersion'] != 1 ||
      price is! Json ||
      [
        'inputPerMillion',
        'outputPerMillion',
      ].any((k) => price[k] is! num || price[k] < 0))
    throw FormatException('Invalid price for $key');
  return {...price, 'currency': table['currency'], 'key': key};
}
