import 'package:flutter_agent_harness/runtime.dart';
import 'l10n.dart';

enum UsageCounter {
  input('inputTokens'),
  output('outputTokens'),
  cached('cachedInputTokens'),
  cacheWrite('cacheWriteTokens'),
  reasoning('reasoningTokens');

  final String key;
  const UsageCounter(this.key);
}

typedef UsageModel = ({String? connection, String? model});
typedef UsageRate = ({UsageModel model, Json? prices});
typedef UsageModelGroup = ({UsageModel configured, String? response});

UsageModel usageModel(Json? model, [String? adapter]) => (
  connection:
      model?['connection'] as String? ??
      model?['provider'] as String? ??
      adapter,
  model: model?['model'] as String?,
);

String modelLabel(UsageModel model, Lang l) {
  final id = model.model ?? l('unknown model', '未知模型');
  return model.connection == null ? id : '${model.connection}/$id';
}

class RequestContext {
  final int tokens;
  final int? window;
  final String method;
  const RequestContext(this.tokens, this.window, this.method);

  int? get percent =>
      window == null || window! <= 0 ? null : (tokens * 100 / window!).round();

  String label(Lang l) => [
    '$tokens${window == null ? '' : '/$window'}',
    if (percent case final int value)
      '(${value == 0 && tokens > 0 ? '<1' : value}%)',
    if (method == 'heuristic') l('estimated', '估算'),
    if (method == 'counted') l('provider count', '服务商计数'),
  ].join(' ');
}

class ModelAttemptUsage {
  final UsageModel model;
  final bool compaction;
  final Json? estimate;
  final counters = <UsageCounter, int>{};
  String? responseModel;
  bool responded = false;

  ModelAttemptUsage(Json row, Json? selection)
    : model = usageModel(selection, row['provider']?['adapter'] as String?),
      compaction = row['purpose'] == 'compaction',
      estimate = row['estimate'] as Json?;

  RequestContext? get context {
    if (compaction) return null;
    final window = estimate?['window'] as int?;
    final input = counters[UsageCounter.input];
    if (input != null) return RequestContext(input, window, 'reported');
    if (estimate?['total'] case final int tokens) {
      return RequestContext(
        tokens,
        window,
        estimate?['method'] == 'counted' ? 'counted' : 'heuristic',
      );
    }
    return null;
  }

  void add(Json row) {
    if (row['type'] == 'modelResponded') responded = true;
    if (row['responseModel'] case final String name) responseModel = name;
    final usage = row['usage'];
    if (usage is! Map || usage['source'] == 'estimated') return;
    for (final field in UsageCounter.values) {
      if (usage[field.key] case final int count when count >= 0) {
        counters[field] = count;
      }
    }
  }
}

/// Folds cumulative provider reports and the terminal event into one record
/// per request. Old journals may only have a terminal event and run snapshot.
List<ModelAttemptUsage> modelUsage(Iterable<Json> rows) {
  final attempts = <Object, ModelAttemptUsage>{};
  final selections = <Object?, Json>{};
  for (final row in rows) {
    final run = row['runId'];
    final id = row['attemptId'];
    switch (row['type']) {
      case 'configSnapshot' when row['model'] is Json:
        selections[run] = row['model'];
      case 'runResumed' || 'runPaused' || 'runFinished':
        // Older resumes did not record which connection was selected.
        selections.remove(run);
      case 'modelRequested' when id != null:
        attempts.putIfAbsent(
          id,
          () => ModelAttemptUsage(row, row['model'] ?? selections[run]),
        );
      case 'modelUsageReported' ||
          'modelResponded' ||
          'modelAttemptFailed' ||
          'modelAttemptAborted':
        if (id == null && row['usage'] == null) continue;
        attempts
            .putIfAbsent(
              id ?? row,
              () => ModelAttemptUsage(row, row['model'] ?? selections[run]),
            )
            .add(row);
    }
  }
  return attempts.values.toList();
}

class UsageTotals {
  final Map<UsageCounter, int> _sums = {}, _coverage = {};
  final _models = <UsageModel>{}, _responses = <String>{};
  int attempts = 0, partial = 0;

  UsageTotals(Iterable<ModelAttemptUsage> evidence) {
    for (final attempt in evidence) {
      attempts++;
      if (!attempt.responded) partial++;
      _models.add(attempt.model);
      if (attempt.responseModel case final String name) _responses.add(name);
      for (final entry in attempt.counters.entries) {
        _sums.update(
          entry.key,
          (n) => n + entry.value,
          ifAbsent: () => entry.value,
        );
        _coverage.update(entry.key, (n) => n + 1, ifAbsent: () => 1);
      }
    }
  }

  int? operator [](UsageCounter counter) => _sums[counter];

  int? get tokens =>
      _sums.containsKey(UsageCounter.input) ||
          _sums.containsKey(UsageCounter.output)
      ? (_sums[UsageCounter.input] ?? 0) + (_sums[UsageCounter.output] ?? 0)
      : null;

  bool get complete =>
      _coverage[UsageCounter.input] == attempts &&
      _coverage[UsageCounter.output] == attempts &&
      partial == 0;

  String? estimatedCost(UsageRate rate, {bool symbol = false}) {
    final prices = rate.prices;
    if (prices == null ||
        !complete ||
        _models.singleOrNull != rate.model ||
        _responses.length > 1) {
      return null;
    }
    final amount =
        (_sums[UsageCounter.input]! * prices['inputPerMillion'] +
            _sums[UsageCounter.output]! * prices['outputPerMillion']) /
        1000000;
    final currency = prices['currency'];
    return '${symbol && currency == 'USD' ? '\$' : '$currency '}${amount.toStringAsFixed(4)}';
  }

  String label(Lang l, {bool details = false, bool turn = false}) {
    if (_sums.isEmpty) return l('not reported by provider', '服务商未报告用量');
    String count(UsageCounter counter) {
      final value = _sums[counter];
      if (value == null) return '—';
      return '${_coverage[counter] == attempts ? '' : '≥'}$value';
    }

    return [
      l(
        '${count(UsageCounter.input)} in / ${count(UsageCounter.output)} out tokens${turn ? ' (turn)' : ''}',
        '输入 ${count(UsageCounter.input)} / 输出 ${count(UsageCounter.output)} token${turn ? '（本轮）' : ''}',
      ),
      if (details || _sums.containsKey(UsageCounter.cached))
        l(
          '${count(UsageCounter.cached)} cached',
          '缓存读取 ${count(UsageCounter.cached)}',
        ),
      if (details || _sums.containsKey(UsageCounter.cacheWrite))
        l(
          '${count(UsageCounter.cacheWrite)} cache write',
          '缓存写入 ${count(UsageCounter.cacheWrite)}',
        ),
      if (details || _sums.containsKey(UsageCounter.reasoning))
        l(
          '${count(UsageCounter.reasoning)} reasoning',
          '推理 ${count(UsageCounter.reasoning)}',
        ),
      if (partial > 0)
        l(
          '$partial partial ${partial == 1 ? 'attempt' : 'attempts'}',
          '$partial 次未完整返回',
        ),
    ].join(' · ');
  }
}

Map<UsageModelGroup, List<ModelAttemptUsage>> usageByModel(
  Iterable<ModelAttemptUsage> evidence,
) {
  final groups = <UsageModelGroup, List<ModelAttemptUsage>>{};
  for (final attempt in evidence) {
    final response = attempt.responseModel;
    final key = (
      configured: attempt.model,
      response: response == attempt.model.model ? null : response,
    );
    (groups[key] ??= []).add(attempt);
  }
  return groups;
}

String usageModelLabel(UsageModelGroup group, Lang l) {
  final configured = modelLabel(group.configured, l);
  return group.response == null
      ? configured
      : '$configured (${l('response', '响应模型')} ${group.response})';
}

String? usageFooter(List<ModelAttemptUsage> attempts, Lang l, UsageRate rate) {
  if (attempts.isEmpty) return null;
  final groups = usageByModel(attempts).keys;
  final context = attempts.where((a) => !a.compaction).lastOrNull?.context;
  final totals = UsageTotals(attempts);
  return [
    '${l('usage:', '用量：')} ${groups.map((g) => usageModelLabel(g, l)).join(', ')}',
    totals.label(l, turn: attempts.any((a) => !a.compaction)),
    if (context != null) '${l('ctx', '上下文')} ${context.label(l)}',
    if (totals.estimatedCost(rate, symbol: true) case final String cost)
      l('cost $cost (estimate)', '费用 $cost（估算）'),
  ].join(' · ');
}
