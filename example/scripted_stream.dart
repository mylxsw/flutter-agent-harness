import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/budget.dart';
import 'scripted_agent.dart';

Future<Reply> longTask(List<Json> history, Map<String, Json> schemas) async {
  final fault = Platform.environment['HARNESS_TEST_MODEL_FAULT'] ?? '';
  if (history.last['origin'] == 'compaction' &&
      fault.contains('summaryInvalid@'))
    return Reply.answer('Invalid summary');
  if (history.last['origin'] == 'compaction' && fault.contains('summaryError@'))
    throw const ModelError('transient');
  if (history.last['origin'] == 'compaction')
    return Reply.answer(
      jsonEncode({
        'goal': 'Continue the current task',
        'progress': ['Earlier tool results are recorded in session history.'],
        'decisions': [],
        'files': [],
        'openItems': [],
        'notes': 'Refer to the preserved user instructions and file versions.',
      }),
    );
  final start = history.lastIndexWhere(
    (e) => e['role'] == 'user' && e['origin'] == null,
  );
  final task = history[start]['text'] as String, turns = history.skip(start);
  final last = history.last, results = turns.where((m) => m['role'] == 'tool');
  final state = history.first['taskState'];
  final current =
      state != null &&
      state['promptSequence'] == history[start]['sourceSequence'];
  if (task == 'repeat') return Reply.call('read_file', {'path': 'note.txt'});
  final bulk = RegExp(r'^bulk (.+) (\d+)$').firstMatch(task);
  if (bulk != null) {
    final n = int.parse(bulk[2]!);
    final prior = current ? state['completedReads'] as int : 0;
    final count = prior + results.where((r) => r['name'] == 'read_file').length;
    return count >= n
        ? Reply.answer('Read $n times')
        : Reply.call('read_file', {'path': bulk[1]});
  }
  if (task.startsWith('recall ')) {
    if (last['name'] != 'history_search')
      return Reply.call('history_search', {'query': task.substring(7)});
    final matches = last['result']['matches'] as List? ?? [];
    return Reply.answer(
      matches.isEmpty
          ? 'Not found'
          : 'Found at sequence ${matches.last['sequence']}',
    );
  }
  final work = RegExp(r'^(work|append) (\d+) (?:on|to) (.+)$').firstMatch(task);
  if (work != null) {
    final append = work[1] == 'append',
        count = int.parse(work[2]!),
        path = work[3]!;
    final prefix = current
        ? state[append ? 'completedEdits' : 'completedReads'] as int
        : 0;
    final steps =
        prefix +
        results
            .where(
              (m) =>
                  m['name'] == (append ? 'edit_file' : 'read_file') &&
                  (m['result']['status'] ?? 'ok') == 'ok',
            )
            .length;
    if (results.isNotEmpty &&
        (results.last['result']['status'] ?? 'ok') != 'ok')
      return Reply.answer('Tool returned ${results.last['result']['status']}');
    if (steps >= count) {
      final steer = turns.where((m) => m['origin'] == 'steer').lastOrNull;
      return Reply.answer(
        append
            ? 'Appended $count lines'
            : 'Worked $count steps${steer == null ? '' : '; steered: ${steer['text']}'}',
      );
    }
    if (append && last['name'] == 'read_file')
      return Reply.call('edit_file', {
        'path': path,
        'expectedVersion': last['result']['version'],
        'content': "${last['result']['content']}line ${steps + 1}\n",
      });
    return Reply.call('read_file', {'path': path});
  }
  final ask = RegExp(
    r'^ask (.+?)(?: options (.+?))?(?: timeout (\d+))?$',
  ).firstMatch(task);
  if (ask != null) {
    final result = results
        .where((r) => r['name'] == 'ask_user')
        .lastOrNull?['result'];
    if (result != null)
      return Reply.answer(
        result['status'] == 'answered'
            ? 'Answer: ${result['text'] ?? result['choiceIds'].join(', ')}'
            : 'Question ${result['status']}',
      );
    return Reply.call('ask_user', {
      'question': ask[1],
      if (ask[2] != null)
        'options': [
          for (final id in ask[2]!.split('|')) {'id': id, 'label': id},
        ],
      if (ask[3] != null) 'timeoutMs': int.parse(ask[3]!) * 1000,
    });
  }
  return scriptedAgent(history, schemas);
}

class ScriptedStream implements ModelClient {
  @override
  String get adapter => 'scripted-stream';
  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    final reply = await longTask(history, schemas);
    final delay = Duration(
      milliseconds:
          int.tryParse(
            Platform.environment['HARNESS_TEST_STEP_DELAY_MS'] ?? '',
          ) ??
          0,
    );
    final text = reply.kind == 'answer' ? reply.text : '';
    final output = <String>[text];
    for (var i = 0; i < text.length; i += 8) {
      if (cancel.cancelled) return;
      yield TextDelta(text.substring(i, (i + 8).clamp(0, text.length)));
      await Future.delayed(delay);
    }
    for (final (index, call) in reply.calls.indexed) {
      final raw = jsonEncode(call.arguments), width = (raw.length + 2) ~/ 3;
      output.add(raw);
      for (var i = 0; i < raw.length; i += width) {
        if (cancel.cancelled) return;
        yield CallFragment(
          index,
          raw.substring(i, (i + width).clamp(0, raw.length)),
          name: i == 0 ? call.name : null,
          id: i == 0 ? newId() : null,
        );
        await Future.delayed(delay);
      }
    }
    yield UsageReported({
      'inputTokens': estimate(history, schemas),
      'outputTokens': tokens(output.join()),
    });
    yield AttemptCompleted(
      reply.kind == 'call' ? 'toolUse' : 'endTurn',
      reply.kind,
    );
  }
}
