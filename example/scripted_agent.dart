import 'package:flutter_agent_harness/runtime.dart';

Future<Reply> scriptedAgent(List<Json> history, Map<String, Json> tools) async {
  final start = history.lastIndexWhere((e) => e['role'] == 'user');
  final task = history[start]['text'] as String;
  final fix = RegExp(
    r'^fix (.+?) replacing (.+?) with (.+?) then run (.+)$',
  ).firstMatch(task);
  final command = RegExp(r'^(run|start) (.+)$').firstMatch(task);
  if (command != null || fix != null) {
    final tokens = (fix?[4] ?? command![2]!).split(RegExp(r'\s+'));
    final background = command?[1] == 'start';
    Reply run() => Reply.call('run_command', {
      'executable': tokens.first,
      'args': tokens.skip(1).toList(),
      if (background) 'background': true,
    });
    final last = history.last;
    if (last['role'] == 'user') return run();
    final result = last['result'] as Json;
    if (background) {
      if (result['status'] == 'running')
        return Reply.call('job_status', {
          'jobId': result['jobId'],
          'waitMs': 1000,
        });
      return Reply.answer("job ${result['status']} exit ${result['exitCode']}");
    }
    if (last['name'] == 'run_command') {
      if (result['status'] == 'rejected')
        return Reply.answer('rejected: ${result['reason']}');
      if (result['status'] != 'ok') return Reply.answer(result['status']);
      final code = result['exitCode'];
      if (fix == null) {
        final lines = (result['stdout'] as String).trimRight().split('\n');
        return Reply.answer('exit $code: ${lines.last}');
      }
      if (history.skip(start).any((e) => e['name'] == 'edit_file'))
        return Reply.answer(
          code == 0 ? 'Check passed (exit 0)' : 'Check failed (exit $code)',
        );
      if (code == 0) return Reply.answer('Already passing');
      return Reply.call('search_text', {'query': fix[2], 'path': fix[1]});
    }
    if (last['name'] == 'search_text') {
      final matches = result['matches'] as List?;
      if (matches == null || matches.isEmpty)
        return Reply.answer('No match for ${fix![2]}');
      final line = matches.first['line'] as int;
      return Reply.call('read_file', {
        'path': fix![1],
        'startLine': line > 2 ? line - 2 : 1,
        'endLine': line + 2,
      });
    }
    if (last['name'] == 'read_file')
      return Reply.call('edit_file', {
        'path': fix![1],
        'oldText': fix[2],
        'newText': fix[3],
        'expectedVersion': result['version'],
      });
    return result['status'] == 'ok'
        ? run()
        : Reply.answer("Edit ${result['status']}");
  }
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
      'Use find references to TERM, replace OLD with NEW, report, run EXE ARGS, start EXE ARGS, or fix PATH replacing OLD with NEW then run EXE ARGS.',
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
        evidence['result']['startLine'] == null &&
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
