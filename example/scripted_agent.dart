import 'package:flutter_agent_harness/runtime.dart';

Future<Reply> scriptedAgent(List<Json> history, Map<String, Json> tools) async {
  final start = history.lastIndexWhere((e) => e['role'] == 'user');
  final task = history[start]['text'] as String;
  final find = RegExp(
    r'^find references to (.+)$',
    caseSensitive: false,
  ).firstMatch(task);
  final edit = RegExp(
    r'^replace (.+) with (.+)$',
    caseSensitive: false,
  ).firstMatch(task);
  final last = history.last;
  String describe(Json e) => '${e['arguments']['path']}: ${e['result']}';
  if (task == 'report') {
    final e = history
        .where(
          (e) =>
              e['role'] == 'tool' &&
              ['edit_file', 'write_file'].contains(e['name']),
        )
        .lastOrNull;
    return Reply.answer(e == null ? 'No recorded write.' : describe(e));
  }
  if (find == null && edit == null)
    return Reply.answer(
      'Use find references to TERM, replace OLD with NEW, or report.',
    );
  final old = (find ?? edit)![1]!;
  Reply propose(Json read) {
    final result = read['result'];
    return Reply.call('edit_file', {
      'path': result['path'],
      'expectedVersion': result['version'],
      'content': (result['content'] as String).replaceAll(old, edit![2]!),
    });
  }

  if (last['role'] == 'user') {
    if (find != null) return Reply.call('search_text', {'query': old});
    final evidence = history
        .take(start)
        .where((e) => e['role'] == 'tool' && e['name'] == 'read_file')
        .lastOrNull;
    final prior = history
        .take(start)
        .where((e) => e['role'] == 'tool')
        .lastOrNull;
    if (evidence != null &&
        identical(evidence, prior) &&
        (evidence['result']['content'] as String?)?.contains(old) == true)
      return propose(evidence);
    return Reply.call('list_dir', {});
  }
  final result = last['result'] as Json;
  switch (last['name']) {
    case 'list_dir':
      return Reply.call('search_text', {'query': old});
    case 'search_text':
      final matches = result['matches'] as List?;
      return matches == null || matches.isEmpty
          ? Reply.answer('No matching file.')
          : Reply.call('read_file', {'path': matches.first['path']});
    case 'read_file':
      return edit == null || result['content'] == null
          ? Reply.answer(result.toString())
          : propose(last);
    default:
      return Reply.answer(describe(last));
  }
}
