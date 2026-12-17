import 'package:flutter_agent_harness/runtime.dart';
import 'l10n.dart';
import 'render.dart';
import 'workspace_info.dart';

/// Additions, removals and hunks in a unified diff.
(int, int, int) diffStats(String diff) {
  var added = 0, removed = 0, hunks = 0;
  for (final line in diff.split('\n')) {
    if (line.startsWith('@@')) {
      hunks++;
    } else if (line.startsWith('+') && !line.startsWith('+++')) {
      added++;
    } else if (line.startsWith('-') && !line.startsWith('---')) {
      removed++;
    }
  }
  return (added, removed, hunks);
}

/// One unified diff line with its file line number.
class DiffLine {
  final int? number;
  final String marker, text;
  const DiffLine(this.number, this.marker, this.text);
}

/// Unified diff body lines numbered like the design: removals carry the old
/// line number, additions and context the new one.
List<DiffLine> numberedDiff(String diff) {
  final out = <DiffLine>[];
  var oldLine = 0, newLine = 0;
  var numbered = false;
  final header = RegExp(r'^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@');
  for (final line in diff.split('\n')) {
    if (line.startsWith('---') || line.startsWith('+++')) continue;
    final h = header.firstMatch(line);
    if (h != null) {
      oldLine = int.parse(h[1]!);
      newLine = int.parse(h[2]!);
      numbered = true;
      if (out.isNotEmpty) out.add(const DiffLine(null, '⋯', ''));
      continue;
    }
    if (line.startsWith(r'\')) continue;
    if (line.startsWith('-')) {
      out.add(DiffLine(numbered ? oldLine : null, '-', line.substring(1)));
      oldLine++;
    } else if (line.startsWith('+')) {
      out.add(DiffLine(numbered ? newLine : null, '+', line.substring(1)));
      newLine++;
    } else {
      out.add(
        DiffLine(
          numbered ? newLine : null,
          ' ',
          line.isEmpty ? '' : line.substring(1),
        ),
      );
      oldLine++;
      newLine++;
    }
  }
  return out;
}

String failureLabel(String reason, Lang l) => switch (reason) {
  'noMatch' => l('text to replace not found', '没找到要替换的文本'),
  'ambiguousMatch' => l('text matched more than once', '要替换的文本出现了多处'),
  'conflict' => l('file changed since it was read', '文件在读取后被改动'),
  'fileTooLarge' => l('file too large', '文件太大'),
  'outsideWorkspace' => l('outside the workspace', '路径在工作区之外'),
  'executableNotFound' => l('command not found', '找不到这个命令'),
  'blocklisted' => l('blocked by policy', '被策略禁止'),
  'blockedEnv' => l('blocked environment variable', '环境变量被策略禁止'),
  'invalidArguments' => l('invalid arguments', '参数无效'),
  'readFileFirst' => l('read the file before changing it', '请先读取文件再修改'),
  'invalidGlob' => l('invalid file glob', '文件通配模式无效'),
  'invalidRegex' => l('invalid regular expression', '正则表达式无效'),
  'pathNotFound' => l('path not found', '路径不存在'),
  'noChange' => l('nothing to change', '内容没有变化'),
  'notFound' => l('file not found', '文件不存在'),
  'timeout' || 'deadline' => l('timed out', '超时'),
  'interrupted' => l('interrupted', '已中断'),
  'stale' => l('changed after approval', '审批后内容有变化'),
  'steered' => l('skipped for your new message', '因你的新消息而跳过'),
  'approvalDenied' => l('skipped for revision', '等待修改后重新提议'),
  'expired' => l('expired', '已过期'),
  'policy' => l('blocked by policy', '被策略禁止'),
  _ => reason,
};

class ToolOutcome {
  final bool ok;
  final String summary;
  final List<String> output;
  const ToolOutcome(this.ok, this.summary, [this.output = const []]);
}

/// The right-hand summary and any output worth showing for a finished call.
ToolOutcome describeTool(
  String name,
  Json args,
  Json result,
  Lang l, {
  String? diff,
}) {
  final status = result['status'] ?? 'ok';
  final code = result['exitCode'];
  final duration = Duration(
    milliseconds: ((result['durationMs'] as num?) ?? 0).round(),
  );
  List<String> commandOutput() {
    final text = [
      result['stdout'],
      result['stderr'],
    ].whereType<String>().where((s) => s.trim().isNotEmpty).join('\n');
    return text.trimRight().split('\n').where((s) => s.isNotEmpty).toList();
  }

  if (status == 'denied') return ToolOutcome(false, l('denied', '已拒绝'));
  if (status == 'running') {
    return ToolOutcome(true, l('running in the background', '后台运行中'));
  }
  if (status == 'cancelled') {
    return ToolOutcome(
      false,
      [
        l('interrupted', '已中断'),
        if (result['durationMs'] != null) seconds(duration),
        if (code != null) l('exit $code', '退出码 $code'),
      ].join(' · '),
      commandOutput(),
    );
  }
  if (code != null) {
    return code == 0 && status == 'ok'
        ? ToolOutcome(true, seconds(duration), commandOutput())
        : ToolOutcome(
            false,
            '${l('exit $code', '退出码 $code')} · ${seconds(duration)}',
            commandOutput(),
          );
  }
  if (name == 'task_dispatch' &&
      status == 'completed' &&
      result['state'] == 'succeeded') {
    return const ToolOutcome(true, 'completed');
  }
  if (status != 'ok') {
    final reason = (result['reason'] ?? status).toString();
    return ToolOutcome(false, failureLabel(reason, l));
  }
  if (name == 'delete_file') return ToolOutcome(true, l('deleted', '已删除'));
  if (result['files'] is List) {
    final count = result['files'].length;
    return ToolOutcome(true, l('$count files', '$count 个文件'));
  }
  if (diff != null) {
    final (a, r, _) = diffStats(diff);
    return ToolOutcome(true, '+$a −$r');
  }
  if (result['entries'] is List) {
    return ToolOutcome(
      true,
      l('${result['entries'].length} entries', '${result['entries'].length} 项'),
    );
  }
  if (result['matches'] is List) {
    return ToolOutcome(
      true,
      l(
        '${result['matches'].length} matches',
        '${result['matches'].length} 处匹配',
      ),
    );
  }
  if (result['content'] is String) {
    final n = (result['content'] as String).trimRight().split('\n').length;
    return ToolOutcome(true, l('$n lines', '$n 行'));
  }
  if (name == 'ask_user') return ToolOutcome(true, l('answered', '已回答'));
  final text = toolResult(result);
  return ToolOutcome(true, text == 'ok' ? l('done', '完成') : text);
}
