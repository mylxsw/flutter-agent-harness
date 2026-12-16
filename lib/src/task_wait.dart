bool validTaskWait(Map<String, dynamic> spec) {
  final ids = spec['taskIds'];
  return ids is List &&
      ids.isNotEmpty &&
      ids.length <= 64 &&
      ids.every((id) => id is String) &&
      ids.toSet().length == ids.length &&
      const {'all', 'any'}.contains(spec['mode'] ?? 'all');
}

// Order determines the order of the returned results. The sequence cursors
// and host wake metadata belong to the checkpoint, never to the replacement.
bool sameTaskWait(Map<String, dynamic> saved, Object? args) {
  if (args is! Map<String, dynamic>) return false;
  final ids = saved['taskIds'];
  final requested = args['taskIds'];
  if (ids is! List ||
      requested is! List ||
      ids.length != requested.length ||
      (saved['mode'] ?? 'all') != (args['mode'] ?? 'all')) {
    return false;
  }
  for (var i = 0; i < ids.length; i++) {
    if (ids[i] != requested[i]) return false;
  }
  return true;
}

/// An admitted dispatch has a separate durable task receipt.
Object? admittedWaitCallId(Object? wait) =>
    wait is Map<String, dynamic> && wait['dispatch'] is Map<String, dynamic>
    ? wait['toolCallId']
    : null;
