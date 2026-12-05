import 'dart:convert';
import 'runtime.dart';

int tokens(Object? value) =>
    (utf8.encode(value is String ? value : jsonEncode(value)).length + 2) ~/ 3;
int estimate(List<Json> history, Map<String, Json> schemas) {
  var total = 0;
  for (final m in history) {
    total += 8 + tokens(m['text'] ?? m['result'] ?? m['calls'] ?? '');
  }
  for (final t in schemas.entries) {
    total += 16 + tokens(t.value) + tokens(t.key);
  }
  return total;
}

class BudgetLedger {
  final int? tokenLimit;
  final void Function(String, Json) emit;
  final String scope;
  int settled = 0;
  final _reserved = <String, int>{};
  BudgetLedger(this.scope, this.tokenLimit, this.emit, Iterable<Json> history) {
    for (final e in history) {
      final id = e['reservationId'];
      switch (e['type']) {
        case 'budgetReserved':
          _reserved[id] = e['tokens'];
        case 'budgetSettled':
          if (_reserved.remove(id) != null)
            settled += e['actual']['tokens'] as int;
        case 'budgetReleased':
          _reserved.remove(id);
      }
    }
  }
  int get reserved => _reserved.values.fold(0, (a, b) => a + b);
  int? get remaining =>
      tokenLimit == null ? null : tokenLimit! - settled - reserved;
  bool reserve(String id, int claim) {
    if (claim < 0 || _reserved.containsKey(id))
      throw ArgumentError('Invalid reservation');
    if (remaining != null && claim > remaining!) return false;
    emit('budgetReserved', {
      'attemptId': id,
      'reservationId': id,
      'tokens': claim,
      'purpose': 'turn',
      'scopes': [scope],
      'bound': 'estimate',
    });
    _reserved[id] = claim;
    return true;
  }

  void settle(String id, int actual) {
    final claim = _reserved[id] ?? (throw StateError('Unknown reservation'));
    emit('budgetSettled', {
      'reservationId': id,
      'actual': {'tokens': actual},
      'overrun': actual > claim ? actual - claim : 0,
      'bound': 'estimate',
    });
    _reserved.remove(id);
    settled += actual;
  }

  void release(String id, String reason) {
    if (!_reserved.containsKey(id)) throw StateError('Unknown reservation');
    emit('budgetReleased', {'reservationId': id, 'reason': reason});
    _reserved.remove(id);
  }
}
