import 'dart:convert';
import 'dart:math' show min;
import 'package:crypto/crypto.dart';
import 'runtime.dart';
import 'model.dart';
import 'budget.dart';
import 'transcript.dart';

String? visibleText(Json e) => switch (e['type']) {
  'runStarted' => e['message'],
  'replyRegenerated' => e['answer'],
  'inputReceived' when e['visibility'] != 'host' => e['text'],
  'modelResponded'
      when e['purpose'] != 'compaction' && e['kind'] != 'incomplete' =>
    e['content'] ?? e['text'],
  'toolFinished' || 'toolReconciled' => jsonEncode(e['result']),
  'toolProposed' => jsonEncode({
    'name': e['name'],
    'arguments': e['arguments'],
  }),
  'compactionCommitted' => jsonEncode(e['summary']),
  _ => null,
};
String? historyKind(Json event) => switch (event['type']) {
  'runStarted' => 'user',
  'inputReceived' => event['kind'],
  'modelResponded' || 'replyRegenerated' => 'assistant',
  'toolFinished' || 'toolReconciled' => 'toolResult',
  'toolProposed' => 'toolCall',
  'compactionCommitted' => 'summary',
  _ => null,
};

Tool historySearch(List<Json> Function() rows) => Tool(
  (args) {
    final records = Transcript.projectEvents(rows()), ref = args['ref'];
    final applied = records
        .where((e) => e['type'] == 'inputApplied')
        .map((e) => e['inputId'])
        .toSet();
    final events = records
        .where(
          (e) => e['type'] != 'inputReceived' || applied.contains(e['inputId']),
        )
        .toList();
    if (ref is Json) {
      final row = events
          .where((e) => e['sequence'] == ref['sequence'])
          .firstOrNull;
      final text = row == null ? null : visibleText(row);
      if (text == null) throw ToolFailure('unknownReference');
      final bytes = utf8.encode(text),
          offset = args['offset'] ?? 0,
          length = args['length'] ?? 16384;
      if (offset is! int ||
          offset < 0 ||
          offset > bytes.length ||
          length is! int ||
          length < 1 ||
          length > 16384)
        throw ToolFailure('invalidPage');
      final end = (offset + length).clamp(offset, bytes.length);
      return {
        'sequence': ref['sequence'],
        'kind': historyKind(row!),
        'offset': offset,
        'length': end - offset,
        'bytes': bytes.length,
        'data': base64Encode(bytes.sublist(offset, end)),
        'encoding': 'base64',
        'eof': end == bytes.length,
        if (end < bytes.length) 'nextOffset': end,
      };
    }
    final query = args['query'], limit = args['limit'] ?? 20;
    if (query is! String ||
        query.isEmpty ||
        query.length > 200 ||
        limit is! int ||
        limit < 1 ||
        limit > 100)
      throw ToolFailure('invalidQuery');
    final kinds = args['kinds'], rawCursor = args['cursor'];
    if (kinds != null &&
        (kinds is! List ||
            kinds.any(
              (k) => !const [
                'user',
                'steer',
                'context',
                'assistant',
                'toolCall',
                'toolResult',
                'summary',
              ].contains(k),
            )))
      throw ToolFailure('invalidKinds');
    final cursor = rawCursor is String ? int.tryParse(rawCursor) : null;
    if (rawCursor != null && (cursor == null || cursor < 1))
      throw ToolFailure('invalidCursor');
    var total = 0, usedBytes = 0, hasMore = false;
    final matches = <Json>[];
    for (final e in events.reversed) {
      final text = visibleText(e);
      if (text == null) continue;
      final index = text.toLowerCase().indexOf(query.toLowerCase());
      final kind = historyKind(e);
      if (index < 0 || kinds is List && !kinds.contains(kind)) continue;
      total++;
      if (cursor != null && e['sequence'] >= cursor) continue;
      final start = (index - 50).clamp(0, index);
      final excerpt = String.fromCharCodes(
        text.substring(start).runes.take(300),
      );
      final match = {
        'sequence': e['sequence'],
        'runId': e['runId'],
        'kind': kind,
        if (e['toolCallId'] != null) 'toolCallId': e['toolCallId'],
        if (e['name'] != null) 'name': e['name'],
        'excerpt': excerpt,
        'truncated': excerpt.length < text.length,
      };
      usedBytes += utf8.encode(jsonEncode(match)).length + 1;
      if (matches.length == limit || usedBytes > 15800) {
        hasMore = true;
      } else {
        matches.add(match);
      }
    }
    return {
      'matches': matches,
      'total': total,
      'hasMore': hasMore,
      if (hasMore && matches.isNotEmpty)
        'nextCursor': matches.last['sequence'].toString(),
    };
  },
  meta: const ToolMeta(
    'history_search',
    '1.0.0',
    SideEffect.read,
    resourceKind: 'history',
  ),
  schema: {
    'type': 'object',
    'properties': {
      'query': {'type': 'string'},
      'cursor': {'type': 'string'},
      'kinds': {
        'type': 'array',
        'items': {'type': 'string'},
      },
      'ref': {
        'type': 'object',
        'properties': {
          'sequence': {'type': 'integer'},
        },
      },
      'offset': {'type': 'integer'},
      'length': {'type': 'integer'},
      'limit': {'type': 'integer'},
    },
  },
);

class CompactionBudget implements Exception {
  final String reason;
  CompactionBudget(this.reason);
}

class ContextOverflow implements Exception {
  final int usable, requiredTokens;
  ContextOverflow(this.usable, this.requiredTokens);
}

class ContextPlanner {
  final int window, reserve;
  final double compactionRatio;
  final List<Json> Function() rows;
  final Emit emit;
  final Future<void> Function()? commit;
  final DateTime? deadline;
  final void Function()? checkAuthority;
  final ModelClient? client;
  final Json modelIdentity;
  final BudgetLedger? ledger;
  ContextPlanner(
    this.window,
    this.reserve,
    this.rows,
    this.emit,
    this.client, {
    this.ledger,
    this.commit,
    this.deadline,
    this.checkAuthority,
    this.modelIdentity = const {},
    this.compactionRatio = 0.8,
  });
  late double calibration = () {
    for (final event in rows().reversed) {
      if (client != null && event['provider']?['adapter'] != client!.adapter)
        continue;
      if (event['model'] case final Json model
          when modelIdentity.isNotEmpty &&
              modelIdentity.entries.any((e) => model[e.key] != e.value)) {
        continue;
      }
      final estimate = event['estimate'];
      final value =
          event['nextCalibration'] ??
          (estimate is Map ? estimate['calibration'] : null);
      if (value is num) return value.toDouble();
    }
    return 1.0;
  }();
  Map<String, int> parts(List<Json> view, Map<String, Json> tools) =>
      estimateParts(
        view,
        tools,
        instructions: client is ModelInstructions
            ? (client as ModelInstructions).instructions
            : null,
      );
  int rawSize(List<Json> view, Map<String, Json> tools) =>
      parts(view, tools).values.fold(0, (sum, n) => sum + n);
  int calibratedSize(List<Json> view, Map<String, Json> tools) =>
      (rawSize(view, tools) * calibration).ceil();

  int get usable => window - reserve - (window / 10).ceil();
  int get automaticThreshold => compactionRatio <= 0
      ? usable
      : min(usable, (window * compactionRatio).floor());
  Future<List<Json>> prepare(
    List<Json> history,
    Map<String, Json> tools,
    Cancellation cancel, {
    DateTime Function()? clock,
    bool force = false,
    bool inspect = false,
    bool skipCompaction = false,
    Json Function(Json)? protectEvidence,
  }) async {
    final journal = rows();
    final events = Transcript.projectEvents(journal).toList();
    final results = {
      for (final e in events.where(
        (e) => ['toolFinished', 'toolReconciled'].contains(e['type']),
      ))
        e['toolCallId']: e,
    };
    final inputs = events
        .where((e) => e['type'] == 'runStarted' || e['type'] == 'inputApplied')
        .iterator;
    int seq = 0;
    final full = <Json>[];
    for (final m in history) {
      if (m['role'] == 'user' && inputs.moveNext())
        seq = inputs.current['sequence'];
      if (m['role'] == 'assistant' && m['calls'] is List)
        seq = results[m['calls'][0]['toolCallId']]?['sequence'] ?? seq;
      if (m['role'] == 'tool')
        seq = results[m['toolCallId']]?['sequence'] ?? seq;
      full.add({...m, 'sourceSequence': seq});
    }
    var commit = events
        .where((e) => e['type'] == 'compactionCommitted')
        .lastOrNull;
    final reduced = <String>{
      for (final e in events.where((e) => e['type'] == 'contextReduced'))
        ...(e['toolCallIds'] as List).cast<String>(),
    };
    Json stub(Json m) {
      final raw = jsonEncode(m['result']), bytes = utf8.encode(raw);
      return {
        ...m,
        'result': {
          'status': m['result']['status'] ?? 'ok',
          'elided': true,
          'originalBytes': bytes.length,
          'sha256': sha256.convert(bytes).toString(),
          'ref': {
            'sequence': m['sourceSequence'],
            'toolCallId': m['toolCallId'],
          },
          'head': String.fromCharCodes(raw.runes.take(512)),
          'retrieve':
              'Call history_search with ref.sequence ${m['sourceSequence']}.',
        },
      };
    }

    String clip(String text, int sequence) {
      if (utf8.encode(text).length <= 2400) return text;
      final runes = text.runes.toList();
      var each = min(1100, runes.length ~/ 2);
      String candidate() {
        final head = String.fromCharCodes(runes.take(each));
        final tail = String.fromCharCodes(runes.skip(runes.length - each));
        return '$head\n[… sequence $sequence continues; use history_search …]\n$tail';
      }

      while (each > 1 && utf8.encode(candidate()).length > 2400) each--;
      return candidate();
    }

    Json preservePinned(Json m, Json? c) {
      final sequence = m['sourceSequence'];
      final text = m['text'];
      final clipPinned = c?['clipPinned'];
      final clipSequences = clipPinned is List
          ? clipPinned.whereType<int>().toList()
          : const <int>[];
      if (c != null &&
          m['role'] == 'user' &&
          text is String &&
          sequence is int &&
          clipSequences.contains(sequence)) {
        return {...m, 'text': clip(text, sequence)};
      }
      return m;
    }

    List<Json> view() {
      final c = commit;
      return [
        if (c != null)
          {
            'role': 'user',
            'origin': 'summary',
            'text':
                '<conversation-summary sequences="1-${c['toSequence']}">\n${jsonEncode(c['summary'])}\nTask state: ${jsonEncode(c['taskState'])}\n</conversation-summary>',
            'taskState': c['taskState'],
          },
        for (final m in full)
          if (c == null ||
              m['sourceSequence'] > c['toSequence'] ||
              m['role'] == 'user' &&
                  (c['pinned'] as List).contains(m['sourceSequence']))
            reduced.contains(m['toolCallId']) && m['role'] == 'tool'
                ? stub(m)
                : preservePinned(m, c),
      ];
    }

    var messages = view();
    int size() => calibratedSize(messages, tools);
    final before = size();
    if (inspect || !force && !skipCompaction && before < automaticThreshold)
      return messages;
    final added = <String>[];
    for (final m in messages) {
      if (m['role'] == 'tool' &&
          !reduced.contains(m['toolCallId']) &&
          utf8.encode(jsonEncode(m['result'])).length > 8192) {
        added.add(m['toolCallId']);
        reduced.add(m['toolCallId']);
      }
    }
    if (added.isNotEmpty) {
      messages = view();
      emit('contextReduced', {
        'stage': 'elide',
        'toolCallIds': added,
        'before': before,
        'after': size(),
        'thresholdBytes': 8192,
      });
    }
    if (skipCompaction) {
      final needed = size();
      if (needed > usable) throw ContextOverflow(usable, needed);
      return messages;
    }
    if (!force &&
        (compactionRatio <= 0 ? size() <= usable : size() < automaticThreshold))
      return messages;
    // End the prefix at a complete exchange, keeping the newest exchange
    // intact. Tool groups start at their assistant call; ordinary turns start
    // at their user message. A union handles a chat turn followed by tools.
    final starts = [
      for (var i = 0; i < messages.length; i++)
        if (messages[i]['role'] == 'user' ||
            messages[i]['role'] == 'assistant' && messages[i]['calls'] != null)
          i,
    ];
    if (starts.length >= 2) {
      var boundaryIndex = starts.last;
      var tailTokens = estimate(messages.sublist(boundaryIndex), {});
      // Merge older complete exchanges into the tail only while they fit its
      // share, but always leave at least one exchange outside it: a forced
      // compaction must cut before the newest exchange instead of skipping.
      for (var j = starts.length - 2; j >= 1; j--) {
        final next = estimate(messages.sublist(starts[j], boundaryIndex), {});
        if ((tailTokens + next) * calibration > usable * 0.3) break;
        boundaryIndex = starts[j];
        tailTokens += next;
      }
      final boundary = messages[boundaryIndex]['sourceSequence'] as int;
      final cut =
          full
                  .where((m) => m['sourceSequence'] < boundary)
                  .lastOrNull?['sourceSequence']
              as int?;
      if (boundaryIndex > starts.first &&
          cut != null &&
          cut > (commit?['toSequence'] ?? 0)) {
        final id = newId(), attempt = newId();
        final coveredUsers = full
            .where((m) => m['role'] == 'user' && m['sourceSequence'] <= cut)
            .toList();
        final latestUserSequence =
            full.lastWhere((m) => m['role'] == 'user')['sourceSequence'] as int;
        final firstCoveredSequence = coveredUsers.isEmpty
            ? null
            : coveredUsers.first['sourceSequence'] as int;
        final clipPinned =
            firstCoveredSequence != null &&
                firstCoveredSequence != latestUserSequence
            ? [firstCoveredSequence]
            : const <int>[];
        final pinned = <int>{
          if (coveredUsers.isNotEmpty)
            coveredUsers.first['sourceSequence'] as int,
          if (messages[boundaryIndex]['role'] == 'assistant' &&
              coveredUsers.isNotEmpty)
            coveredUsers.last['sourceSequence'] as int,
        }.toList();
        final covered = events
            .where((e) => e['sequence'] is int && e['sequence'] <= cut)
            .toList();
        final prompt = events.lastWhere((e) => e['type'] == 'runStarted');
        final taskState = {
          'prompt': clip(
            prompt['message'] as String,
            prompt['sequence'] as int,
          ),
          'promptSequence': prompt['sequence'],
          'completedEdits': covered
              .where(
                (e) =>
                    e['type'] == 'toolFinished' &&
                    e['runId'] == prompt['runId'] &&
                    e['name'] == 'edit_file' &&
                    e['result']?['status'] == 'ok',
              )
              .length,
          'runId': prompt['runId'],
          'completedReads': covered
              .where(
                (e) =>
                    e['type'] == 'toolFinished' &&
                    e['runId'] == prompt['runId'] &&
                    e['name'] == 'read_file',
              )
              .length,
          'files': {
            for (final e in covered.where(
              (e) =>
                  e['type'] == 'toolFinished' &&
                  e['result']?['version'] != null &&
                  e['arguments']?['path'] != null,
            ))
              e['arguments']['path']: e['result']['version'],
          },
        };
        final instruction =
            'You are compacting a coding conversation. Return only a JSON object with goal and notes strings and progress, decisions, files and openItems arrays.';
        final range = messages
            .where((m) => (m['sourceSequence'] ?? 0) <= cut)
            .toList();
        final summaryInput = {
          'messages': [
            for (final item in range)
              Map.of(item)
                ..remove('continuation')
                ..remove('images'),
          ],
        };
        final safeRange =
            (protectEvidence?.call(summaryInput) ?? summaryInput)['messages'];
        final summaryRequest = [
          {
            'role': 'user',
            'origin': 'compaction',
            'text': '$instruction\n${jsonEncode(safeRange)}',
          },
        ];
        final inputEstimate = estimate(summaryRequest, {});
        if (ledger != null &&
            !ledger!.reserve(
              attempt,
              inputEstimate + 4000,
              output: 4000,
              purpose: 'compaction',
            ))
          throw CompactionBudget(ledger!.shortfall);
        if (ledger?.shared != null && this.commit != null) await this.commit!();
        final compactionBefore = size();
        emit('compactionStarted', {
          'compactionId': id,
          'fromSequence': 1,
          'toSequence': cut,
          'estimateBefore': compactionBefore,
        });
        String priorSummaryEvidence() {
          final summaries = range
              .where((m) => m['origin'] == 'summary' && m['text'] is String)
              .map((m) => m['text'] as String)
              .toList();
          if (summaries.isEmpty) return '';
          return 'Prior compacted summary (bounded; original is in the transcript): '
              '${clip(summaries.last, 0)}';
        }

        String mechanicalConversation() {
          final lines = <String>[];
          var bytes = 0;
          for (final m in range.where(
            (m) =>
                (m['role'] == 'user' &&
                    !pinned.contains(m['sourceSequence'])) ||
                m['role'] == 'assistant' && m['calls'] == null,
          )) {
            final text = m['text'] ?? m['content'];
            if (text is! String || text.trim().isEmpty) continue;
            final sequence = m['sourceSequence'];
            if (sequence is! int) continue;
            final line = '[${sequence}] ${m['role']}: ${clip(text, sequence)}';
            final next = bytes + utf8.encode(line).length + 1;
            if (next > 12000 && lines.isNotEmpty) continue;
            lines.add(line);
            bytes = next;
          }
          return lines.isEmpty
              ? 'No plain conversation turns were covered.'
              : 'Covered conversation (full text remains available via history_search):\n${lines.join('\n')}';
        }

        Json mechanicalSummary() => {
          'goal': taskState['prompt'],
          'progress': [
            for (final e
                in covered
                    .where((e) => e['type'] == 'toolFinished')
                    .toList()
                    .reversed
                    .take(20))
              '[${e['sequence']}] ${e['name']}: ${e['result']['status'] ?? 'ok'}',
          ],
          'decisions': [],
          'files': [],
          'openItems': [],
          'notes': [
            'See history_search for the original results.',
            priorSummaryEvidence(),
            mechanicalConversation(),
          ].where((part) => part.isNotEmpty).join(' '),
        };
        String method = 'mechanical';
        late Json summary;
        final summarizer = client;
        if (summarizer == null) {
          summary = mechanicalSummary();
        } else {
          final metadata = {
            'attemptId': attempt,
            'purpose': 'compaction',
            'provider': {'adapter': summarizer.adapter},
          };
          emit('modelRequested', {
            ...metadata,
            if (modelIdentity.isNotEmpty) 'model': modelIdentity,
          });
          if (this.commit != null) await this.commit!();
          if (cancel.cancelled ||
              deadline != null &&
                  !(clock ?? DateTime.now)().isBefore(deadline!)) {
            final reason = cancel.cancelled ? 'cancelled' : 'deadline';
            emit('modelAttemptAborted', {...metadata, 'reason': reason});
            emit('compactionFailed', {'compactionId': id, 'reason': reason});
            ledger?.release(attempt, reason);
            return messages;
          }
          method = 'model';
          final assembler = ResponseAssembler(
            onAccounting: (data) => emit('modelUsageReported', {
              'attemptId': attempt,
              ...(protectEvidence?.call(data) ?? data),
            }),
          );
          try {
            checkAuthority?.call();
            await for (final delta in summarizer.stream(
              summaryRequest,
              {},
              cancel,
            )) {
              checkAuthority?.call();
              if (cancel.cancelled) break;
              assembler.add(delta);
            }
            checkAuthority?.call();
            if (cancel.cancelled) throw StateError('cancelled');
            final reply = assembler.finish();
            if (reply.kind != 'answer' ||
                utf8.encode(reply.text).length > 16000)
              throw FormatException('Invalid summary length or kind');
            summary = jsonDecode(reply.text) as Json;
            if (summary.length != 6 ||
                summary['goal'] is! String ||
                summary['notes'] is! String ||
                [
                  'progress',
                  'decisions',
                  'openItems',
                  'files',
                ].any((k) => summary[k] is! List))
              throw FormatException('Invalid summary fields');
            emit('modelResponded', {
              ...metadata,
              'kind': 'answer',
              ...(protectEvidence?.call(assembler.accounting()) ??
                  assembler.accounting()),
            });
          } catch (e) {
            try {
              checkAuthority?.call();
            } catch (_) {
              cancel.cancel();
            }
            emit(
              cancel.cancelled ? 'modelAttemptAborted' : 'modelAttemptFailed',
              {
                ...metadata,
                'reason': cancel.cancelled ? 'cancelled' : 'invalidSummary',
                ...(protectEvidence?.call(
                      assembler.accounting(partial: true),
                    ) ??
                    assembler.accounting(partial: true)),
              },
            );
            emit('compactionFailed', {
              'compactionId': id,
              'reason': cancel.cancelled ? 'cancelled' : 'invalidSummary',
              if (!cancel.cancelled) 'fallback': 'mechanical',
            });
            if (cancel.cancelled) return messages;
            method = 'mechanical';
            summary = mechanicalSummary();
          } finally {
            ledger?.settleAttempt(attempt, assembler, inputEstimate);
            if (ledger != null && this.commit != null) await this.commit!();
          }
        }
        checkAuthority?.call();
        final documents = {'summary': summary, 'taskState': taskState};
        final safeDocuments = protectEvidence?.call(documents) ?? documents;
        final previousCommit = commit;
        commit = {
          'compactionId': id,
          'fromSequence': 1,
          'toSequence': cut,
          'sourceSha256': sha256
              .convert(
                utf8.encode(
                  journal
                      .where(
                        (e) => e['sequence'] is int && e['sequence'] <= cut,
                      )
                      .map((e) => '${jsonEncode(e)}\n')
                      .join(),
                ),
              )
              .toString(),
          ...safeDocuments,
          'method': method,
          'pinned': pinned,
          'clipPinned': clipPinned,
        };
        messages = view();
        final compactedSize = size();
        if (compactedSize >= compactionBefore) {
          commit = previousCommit;
          messages = view();
          emit('compactionSkipped', {
            'compactionId': id,
            'reason': 'nonShrinkingSummary',
            'estimateBefore': compactionBefore,
            'estimateAfter': compactedSize,
          });
        } else {
          emit('compactionCommitted', {
            ...commit,
            'estimateAfter': compactedSize,
          });
        }
      } else if (force) {
        emit('compactionSkipped', {
          'reason': starts.length < 2 ? 'noActionablePrefix' : 'noProgress',
          'estimate': before,
          'threshold': usable,
        });
      }
    } else if (force) {
      emit('compactionSkipped', {
        'reason': 'noActionablePrefix',
        'estimate': before,
        'threshold': usable,
      });
    }
    final needed = size();
    if (needed > usable) throw ContextOverflow(usable, needed);
    return messages;
  }
}
