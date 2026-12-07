import 'dart:io';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:flutter_agent_harness/transcript.dart';
import 'package:path/path.dart' as p;
import 'l10n.dart';
import 'render.dart';
import 'tool_summary.dart';

/// Removes the terminal output a `!` command attached to a message.
String visibleMessage(String message) {
  final match = shellContext.firstMatch(message);
  return match == null ? message : message.substring(match.end).trimLeft();
}

final shellContext = RegExp(
  r'^(?:<terminal-output command="[^"]*" exit="[^"]*">\n[\s\S]*?\n</terminal-output>\n)+',
);

/// A row in the session list, read from the session journal.
class SessionSummary {
  final Directory directory;
  final String title;
  final int turns, files;
  final int? branchPoint;
  final DateTime updated;
  final String? model, paused, interruptedTool;
  final bool interrupted;
  final List<(String, String, String)> steps;
  SessionSummary._(
    this.directory,
    this.title,
    this.turns,
    this.files,
    this.branchPoint,
    this.updated,
    this.model,
    this.paused,
    this.interrupted,
    this.interruptedTool,
    this.steps,
  );
  String get id => p.basename(directory.path);

  static SessionSummary read(Directory dir, Lang l) {
    final rows = Session.history(dir).toList();
    final t = Transcript.fold(rows);
    final first = t.starts.values
        .map((e) => visibleMessage((e['message'] ?? '').toString()))
        .where((m) => m.trim().isNotEmpty)
        .firstOrNull;
    final changed = <String>{};
    final proposed = <String, Json>{};
    final steps = <(String, String, String)>[];
    String? model;
    for (final e in rows) {
      final m = e['model'];
      if (m is Map && m['model'] is String) model = m['model'];
      switch (e['type']) {
        case 'runStarted':
          final text = visibleMessage((e['message'] ?? '').toString());
          if (text.trim().isNotEmpty) steps.add(('›', text, ''));
        case 'modelResponded' when e['purpose'] != 'compaction':
          final text = (e['kind'] == 'call' ? e['content'] : e['text']);
          if (text is String && text.trim().isNotEmpty) {
            steps.add(('●', text.trim(), ''));
          }
        case 'toolProposed':
          proposed[e['toolCallId'].toString()] = e;
        case 'toolFinished' || 'toolReconciled':
          final call = proposed[e['toolCallId'].toString()];
          if (call == null) break;
          final name = call['name'].toString();
          final args = (call['arguments'] as Json?) ?? {};
          final result = (e['result'] as Json?) ?? {};
          final diff = rows
              .where(
                (r) =>
                    r['toolCallId'] == e['toolCallId'] && r['diff'] is String,
              )
              .map((r) => r['diff'] as String)
              .lastOrNull;
          final outcome = describeTool(name, args, result, l, diff: diff);
          if (outcome.ok &&
              ['edit_file', 'write_file', 'delete_file'].contains(name) &&
              args['path'] is String) {
            changed.add(args['path']);
          }
          steps.add((
            outcome.ok ? '✓' : '✗',
            '$name  ${target(args)}',
            outcome.summary,
          ));
      }
    }
    final pause = t.pause;
    // A crash while an approval was open is reported as waiting for it,
    // before and after the recovery is recorded.
    final lastRun = t.interrupted.lastOrNull?['runId'] as String?;
    final awaiting = lastRun == null
        ? const <Map<String, Object?>>[]
        : t.awaitingApproval(lastRun);
    final checkpoint = pause?['checkpoint']?['next']?['calls'] as List?;
    final pausedReason =
        pause?['reason'] ?? (awaiting.isNotEmpty ? 'awaitingApproval' : null);
    final open = t.interrupted.isNotEmpty && pausedReason == null;
    final pending = t.calls.values
        .where(
          (c) =>
              c['type'] == 'approvalRequested' ||
              c['type'] == 'toolProposed' ||
              c['type'] == 'toolStarted',
        )
        .lastOrNull;
    return SessionSummary._(
      dir,
      (first ?? l('(empty)', '（空会话）')).replaceAll(RegExp(r'\s+'), ' '),
      t.starts.length,
      changed.length,
      rows
              .where((e) => e['type'] == 'sessionBranched')
              .lastOrNull?['sourceSequence']
          as int?,
      File(p.join(dir.path, 'events.jsonl')).lastModifiedSync(),
      model,
      pausedReason,
      open,
      open
          ? (pending?['name'] as Object?)?.toString()
          : pausedReason == 'awaitingApproval'
          ? ((awaiting.firstOrNull ?? checkpoint?.firstOrNull)?['name']
                    as Object?)
                ?.toString()
          : null,
      steps.length > 5 ? steps.sublist(steps.length - 5) : steps,
    );
  }
}
