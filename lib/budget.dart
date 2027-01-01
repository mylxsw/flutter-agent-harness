import 'dart:convert';
import 'dart:async';
import 'runtime.dart';
import 'model.dart';

int tokens(Object? value) =>
    (utf8.encode(value is String ? value : jsonEncode(value)).length + 2) ~/ 3;
Map<String, int> estimateParts(
  List<Json> history,
  Map<String, Json> schemas, {
  String? instructions,
}) {
  var messages = 0, toolResults = 0, tools = 0;
  for (final m in history) {
    if (m['role'] == 'tool') {
      toolResults += 8 + tokens(m['result']);
    } else {
      messages +=
          8 +
          tokens(m['text'] ?? m['calls'] ?? '') +
          tokens(m['preamble'] ?? '') +
          // The provider meters pixels, so avoid treating base64 as text.
          1024 * imageBlocks(m).length;
    }
  }
  for (final entry in schemas.entries) {
    tools += 16 + tokens(entry.key) + tokens(entry.value);
  }
  return {
    'instructions': tokens(instructions ?? ''),
    'tools': tools,
    'messages': messages,
    'toolResults': toolResults,
  };
}

int estimate(List<Json> history, Map<String, Json> schemas) =>
    estimateParts(history, schemas).values.fold(0, (sum, n) => sum + n);

typedef BudgetCeiling = ({int? tokens, int? costMicros});

/// Null means the lease was busy and no reservation was attempted.
/// Resolve the current guard again before retrying.
typedef ReservationGuard =
    FutureOr<bool?> Function(bool Function() reserve, bool Function() stopped);
typedef BudgetUsage = ({int tokens, int costMicros});

class BudgetLedger {
  int? tokenLimit, costLimit;
  BudgetLedger? shared;
  BudgetCeiling Function()? sessionRemaining;
  // Descendants can outlive the writer that supplied sessionRemaining.
  ReservationGuard? guardReservation;
  final Json? prices;
  final bool independentPrices;
  final _heldCosts = <String, int>{};
  int spent = 0;
  String shortfall = 'tokenBudget';
  int cost(int input, int output) => prices == null
      ? 0
      : ((prices!['inputPerMillion'] as num) * input +
                (prices!['outputPerMillion'] as num) * output)
            .ceil();
  final void Function(String, Json) emit;
  final String scope;
  final String? parentScope;
  int settled = 0;
  final _reserved = <String, int>{};
  BudgetLedger(
    this.scope,
    this.tokenLimit,
    this.emit,
    Iterable<Json> history, {
    this.parentScope,
    this.costLimit,
    this.prices,
    this.independentPrices = false,
    this.shared,
    this.sessionRemaining,
  }) {
    for (final e in history) {
      final id = e['reservationId'];
      switch (e['type']) {
        case 'budgetReserved':
          _reserved[id] = e['tokens'];
          _heldCosts[id] = e['costMicros'] ?? 0;
        case 'budgetSettled':
          _heldCosts.remove(id);
          spent += e['actual']['costMicros'] as int? ?? 0;
          if (_reserved.remove(id) != null || e['carryForward'] == true)
            settled += e['actual']['tokens'] as int;
        case 'budgetReleased':
          _heldCosts.remove(id);
          _reserved.remove(id);
      }
    }
  }
  bool get tokenOverrun =>
      (shared?.tokenOverrun ?? false) ||
      (sessionRemaining?.call().tokens ?? 0) < 0 ||
      tokenLimit != null && settled > tokenLimit!;
  bool get costOverrun =>
      (shared?.costOverrun ?? false) ||
      (sessionRemaining?.call().costMicros ?? 0) < 0 ||
      costLimit != null && spent > costLimit!;
  String? get exhausted {
    final remaining = sessionRemaining?.call();
    if (remaining?.tokens case final amount? when amount <= 0)
      return 'tokenBudget';
    if (remaining?.costMicros case final amount? when amount <= 0)
      return 'costBudget';
    return shared?.exhausted ?? _exhausted;
  }

  String? get _exhausted => _remaining != null && _remaining! <= 0
      ? 'tokenBudget'
      : costLimit != null && spent >= costLimit!
      ? 'costBudget'
      : null;
  int get reserved => _reserved.values.fold(0, (a, b) => a + b);
  int? get _remaining =>
      tokenLimit == null ? null : tokenLimit! - settled - reserved;
  int? get remaining {
    final sharedTokens = shared?.remaining ?? sessionRemaining?.call().tokens;
    final local = _remaining;
    if (local == null) return sharedTokens;
    return sharedTokens == null || local < sharedTokens ? local : sharedTokens;
  }

  bool reserve(
    String id,
    int claim, {
    int output = 0,
    String purpose = 'turn',
  }) => _reserve(
    id,
    claim,
    output,
    purpose,
    scope,
    independentPrices ? this : null,
  );

  bool _reserve(
    String id,
    int claim,
    int output,
    String purpose,
    String origin,
    BudgetLedger? pricing,
  ) {
    if (claim < 0 || _reserved.containsKey(id))
      throw ArgumentError('Invalid reservation');
    final rate = pricing ?? this;
    final projected = rate.cost(claim - output, output);
    final incompatibleCurrency =
        pricing != null &&
        rate.prices != null &&
        rate.prices!['currency'] != (prices?['currency'] ?? 'USD');
    final limit = costLimit;
    if (incompatibleCurrency ||
        limit != null &&
            (pricing != null && rate.prices == null ||
                projected >
                    limit -
                        spent -
                        _heldCosts.values.fold<int>(0, (a, b) => a + b))) {
      shortfall = 'costBudget';
      return false;
    }
    shortfall = 'tokenBudget';
    if (_remaining != null && claim > _remaining!) return false;
    final session = sessionRemaining?.call();
    if (session?.costMicros case final amount?
        when rate.prices == null || projected > amount) {
      shortfall = 'costBudget';
      return false;
    }
    if (session?.tokens case final amount? when claim > amount) return false;
    if (shared case final parent?) {
      if (!parent._reserve(id, claim, output, purpose, origin, pricing)) {
        shortfall = parent.shortfall;
        return false;
      }
    }
    emit('budgetReserved', {
      'attemptId': id,
      'reservationId': id,
      'tokens': claim,
      if (rate.prices != null) 'costMicros': projected,
      'purpose': purpose,
      'scopes': [scope, if (parentScope != null) parentScope],
      if (origin != scope) 'originScope': origin,
      'bound': 'estimate',
    });
    _reserved[id] = claim;
    _heldCosts[id] = projected;
    return true;
  }

  /// Usage frames are cumulative and can omit one side of the charge.
  void settleAttempt(String id, ResponseAssembler attempt, int inputEstimate) {
    final input = attempt.usage['inputTokens'] as int? ?? inputEstimate;
    final output =
        attempt.usage['outputTokens'] as int? ?? attempt.estimatedOutputTokens;
    settle(id, input + output, output: output);
  }

  void settle(String id, int actual, {int output = 0, int? costMicros}) =>
      _settle(id, actual, output, costMicros, independentPrices ? this : null);

  void _settle(
    String id,
    int actual,
    int output,
    int? costMicros,
    BudgetLedger? pricing,
  ) {
    final claim = _reserved[id] ?? (throw StateError('Unknown reservation'));
    final rate = pricing ?? this;
    final actualCost = costMicros ?? rate.cost(actual - output, output);
    emit('budgetSettled', {
      'reservationId': id,
      'actual': {
        'tokens': actual,
        if (rate.prices != null || costMicros != null) 'costMicros': actualCost,
      },
      'overrun': actual > claim ? actual - claim : 0,
      'bound': 'estimate',
    });
    shared?._settle(id, actual, output, costMicros, pricing);
    _reserved.remove(id);
    settled += actual;
    spent += actualCost;
    _heldCosts.remove(id);
  }

  void release(String id, String reason) {
    if (!_reserved.containsKey(id)) throw StateError('Unknown reservation');
    _heldCosts.remove(id);
    shared?.release(id, reason);
    emit('budgetReleased', {'reservationId': id, 'reason': reason});
    _reserved.remove(id);
  }
}
