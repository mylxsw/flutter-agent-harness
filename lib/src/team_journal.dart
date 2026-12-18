part of '../tasks.dart';

const _teamSpecFields = [
  'id',
  'prompt',
  'reviewer',
  'reviewerBinding',
  'workers',
  'dependencies',
];

/// Validate before appending and against the same projection during replay.
/// Team actions and their task receipts share one durable append order.
void _checkTeamEvent(
  Json event,
  TeamState state,
  TaskRecord? Function(String id) taskFor,
) {
  Never invalid() => throw const FormatException('Invalid team history');
  bool text(Object? value, int limit) =>
      value is String &&
      value.trim().isNotEmpty &&
      utf8.encode(value).length <= limit;
  bool binding(Object? value) =>
      value is String && RegExp(r'^[a-f0-9]{64}$').hasMatch(value);
  bool same(Json left, Json right) => digest(left) == digest(right);
  final session = event['session'];
  if (!text(session, 256) || event.length != 2) invalid();

  TaskRecord actor(Object? id, {bool terminal = false}) {
    final task = id is String ? taskFor(id) : null;
    if (task == null ||
        task.owner != session ||
        !task.teamMember ||
        task.parentTaskId != null ||
        task.workItem != null ||
        task._data['workspaceMode'] != TaskWorkspaceMode.inheritReadonly.wire ||
        task._data['executor'] != task.target ||
        task._data['childRunId'] is! String ||
        !binding(task._data['roleBinding']) ||
        (terminal
            ? !task.state.terminal
            : task.state != TaskState.running ||
                  task._data['teamStopped'] == true ||
                  !permissionModes.contains(task._data['permissionMode']) ||
                  task._data['permissionMode'] == 'plan'))
      invalid();
    return task;
  }

  void match(TaskRecord task, Object? target, Object? roleBinding) {
    if (task.target != target || task._data['roleBinding'] != roleBinding) {
      invalid();
    }
  }

  if (event['item'] case final Json item) {
    final id = item['id'];
    final version = item['version'];
    if (!text(id, 64) || version is! int || version < 0) invalid();
    final previous = state.items[id];
    if (previous == null) {
      final specs = {for (final key in _teamSpecFields) key: item[key]};
      final workers = item['workers'];
      final dependencies = item['dependencies'];
      if (item['state'] != 'open' ||
          version != 0 ||
          !text(item['prompt'], 16384) ||
          !text(item['reviewer'], 64) ||
          !binding(item['reviewerBinding']) ||
          workers is! Json ||
          workers.isEmpty ||
          workers.length > 32 ||
          workers.containsKey(item['reviewer']) ||
          workers.entries.any((e) => !text(e.key, 64) || !binding(e.value)) ||
          dependencies is! List ||
          dependencies.length > 32 ||
          dependencies.any((dep) => !state.items.containsKey(dep)) ||
          !same(item, {
            ...specs,
            'spec': digest(specs),
            'state': 'open',
            'version': 0,
          })) {
        invalid();
      }
      return;
    }

    final expected = {...previous, 'state': item['state']};
    switch (item['state']) {
      case 'claimed':
        final priorState = previous['state'];
        final holder = actor(item['holder']);
        final workers = previous['workers'] as Json;
        match(holder, holder.target, workers[holder.target]);
        if (priorState == 'claimed') {
          if (previous['holder'] == holder.id) invalid();
          actor(previous['holder'], terminal: true);
        }
        if (!(priorState == 'open' ||
                priorState == 'returned' ||
                priorState == 'claimed') ||
            (previous['dependencies'] as List).any(
              (dep) => state.items[dep]?['state'] != 'approved',
            ) ||
            state.items.values.any(
              (row) => row['state'] == 'claimed' && row['holder'] == holder.id,
            )) {
          invalid();
        }
        expected
          ..['holder'] = holder.id
          ..['version'] = (previous['version'] as int) + 1
          ..remove('output');
      case 'submitted':
        if (previous['state'] != 'claimed' || !text(item['output'], 16384)) {
          invalid();
        }
        actor(previous['holder']);
        expected['output'] = item['output'];
      case 'approved' || 'returned' || 'exhausted':
        if (previous['state'] != 'submitted') invalid();
        final reviewer = actor(item['reviewTaskId']);
        match(reviewer, previous['reviewer'], previous['reviewerBinding']);
        if (reviewer.id == previous['holder']) invalid();
        expected['reviewTaskId'] = reviewer.id;
        if (item['state'] != 'approved') {
          if (!text(item['feedback'], 4096) ||
              previous.containsKey('feedback') !=
                  (item['state'] == 'exhausted')) {
            invalid();
          }
          expected['feedback'] = item['feedback'];
        }
      default:
        invalid();
    }
    if (!same(item, expected)) invalid();
    return;
  }

  if (event['message'] case final Json message) {
    final sender = actor(message['senderTaskId']);
    if (!binding(message['id']) ||
        state.mail.containsKey(message['id']) ||
        message['sender'] != sender.target ||
        message['peer'] == sender.target ||
        !text(message['peer'], 64) ||
        !binding(message['peerBinding']) ||
        !text(message['text'], 4096))
      invalid();
    return;
  }

  Json pendingMessage(Object? id) {
    final message = state.mail[id];
    if (message == null || state.acknowledgements.contains(id)) invalid();
    return message;
  }

  if (event['deliveries'] case final Json deliveries) {
    if (deliveries.isEmpty || deliveries.length > 32) invalid();
    String? recipient;
    for (final entry in deliveries.entries) {
      final message = pendingMessage(entry.key);
      final holder = actor(entry.value);
      match(holder, message['peer'], message['peerBinding']);
      if (recipient != null && recipient != holder.id) invalid();
      recipient = holder.id;
      if (state.deliveryOwners[entry.key] case final String old) {
        if (old == holder.id) invalid();
        actor(old, terminal: true);
      }
    }
    return;
  }
  if (event['processing'] case final Json receipt) {
    final id = receipt['id'];
    final message = pendingMessage(id);
    final holder = actor(receipt['taskId']);
    match(holder, message['peer'], message['peerBinding']);
    if (state.deliveryOwners[id] != holder.id ||
        state.processing.containsKey(id) ||
        !text(receipt['output'], 16384))
      invalid();
    return;
  }
  if (event['ack'] case final String id) {
    final message = pendingMessage(id);
    match(
      actor(state.deliveryOwners[id]),
      message['peer'],
      message['peerBinding'],
    );
    return;
  }
  invalid();
}
