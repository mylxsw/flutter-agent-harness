import 'dart:async';
import 'dart:convert';

import 'package:flutter_agent_harness/runtime.dart' show Json;
import 'package:flutter_agent_harness/tasks.dart' show TaskState;

import 'conversation.dart';

extension TaskPicker on ConversationScreen {
  Future<void> showTasks() async {
    if (agent.session == null) {
      notice(l('No session yet.', '当前没有会话。'));
      return;
    }
    String? selected;
    String error = '';
    while (changed != null) {
      final entries = <Option>[];
      final panel = Picker(
        l('Tasks', '任务'),
        entries,
        kind: PickerKind.tasks,
        subtitle: error.isEmpty ? l('Loading…', '加载中…') : error,
        hint: l(
          '↑↓ select · Enter details · x cancel task · Esc close',
          '↑↓ 选择 · Enter 详情 · x 取消任务 · Esc 关闭',
        ),
      );
      error = '';
      var refreshing = false;
      Future<void> refresh() async {
        if (refreshing || panel.answer.isCompleted) return;
        refreshing = true;
        try {
          final rows = await agent.listTasks();
          if (panel.answer.isCompleted) return;
          final current =
              entries.elementAtOrNull(panel.selected)?.value ?? selected;
          entries
            ..clear()
            ..addAll(rows.reversed.map(_option));
          panel.selected = entries.indexWhere((row) => row.value == current);
          if (panel.selected < 0) panel.selected = 0;
          panel.subtitle = entries.isEmpty ? l('No tasks', '没有任务') : '';
        } on Object catch (e) {
          if (!panel.answer.isCompleted) panel.subtitle = clean('$e');
        } finally {
          refreshing = false;
          if (!panel.answer.isCompleted) changed?.call();
        }
      }

      final pick = choose(panel);
      final timer = Timer.periodic(
        const Duration(seconds: 1),
        (_) => unawaited(refresh()),
      );
      unawaited(refresh());
      final action = await pick.whenComplete(timer.cancel);
      if (action == null || changed == null) return;
      if (action.startsWith('cancel ')) {
        selected = action.substring(7);
        try {
          await agent.cancelTask(selected);
        } on Object catch (e) {
          notice(clean('$e'));
          error = clean('$e');
        }
        continue;
      }
      selected = action;
      final row =
          entries.firstWhere((option) => option.value == action).data as Json;
      await choose(
        Picker(
          clean(row['taskTitle'] as String),
          const [],
          kind: PickerKind.help,
          detail: clean(_detail(row)),
          hint: l('↑↓ scroll · Esc back', '↑↓ 滚动 · Esc 返回'),
        ),
      );
    }
  }

  Option _option(Json row) {
    final state = row['state'] as String;
    final terminal = TaskState.values.any((s) => s.terminal && s.wire == state);
    final next = row['nextPollInMs'] as int?;
    final interval = next != null
        ? l('poll in ${(next / 1000).ceil()}s', '${(next / 1000).ceil()} 秒后轮询')
        : row['polling'] == true
        ? l('watching', '监控中')
        : '';
    final data = _external(row);
    final approvalCount = state == 'waiting_approval'
        ? switch (data?['approvals']) {
            final List approvals when approvals.isNotEmpty => approvals.length,
            _ => 1,
          }
        : 0;
    return Option(
      row['taskTitle'] as String,
      row['taskId'] as String,
      cells: [
        [
          state,
          if (interval.isNotEmpty) interval,
          if (approvalCount > 0)
            l('$approvalCount approval(s)', '$approvalCount 个待审批'),
          if (row['artifacts'] != null || data?['artifacts'] != null)
            l('artifacts', '产物'),
        ].join(' · '),
        row['taskTitle'] as String,
      ],
      data: row,
      key: terminal ? null : 'x',
    );
  }

  Json? _external(Json row) => (row['external'] as Json?)?['data'] as Json?;

  String _detail(Json row) {
    final data = _external(row);
    return const JsonEncoder.withIndent('  ').convert({
      for (final key in [
        'taskId',
        'target',
        'state',
        'pollCount',
        'nextPollAt',
      ])
        if (row.containsKey(key)) key: row[key],
      if (row['state'] == 'waiting_approval')
        'approvals': data?['approvals'] ?? row['approval'],
      if (row['state'] == 'waiting_input') 'input': row['input'] ?? data,
      'result': data?['answer'] ?? row['answer'] ?? row['output'],
      'artifacts': data?['artifacts'] ?? row['artifacts'],
      if (row['reason'] != null || data?['stopReason'] != null)
        'reason': row['reason'] ?? data?['stopReason'],
    });
  }
}
