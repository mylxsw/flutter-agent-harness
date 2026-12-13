// A single synchronous event traversal may call the same host redactor for
// every key and scalar. Keep a lazy snapshot per source only for that traversal.
// Never retain it across an await, a nested event, or an authorization check.
Map<Object, List<String>>? _active;

T withEvidenceSnapshot<T>(T Function() visit) {
  final outer = _active;
  _active = Map.identity();
  try {
    return visit();
  } finally {
    _active = outer;
  }
}

Iterable<String> evidenceValues(
  Object source,
  Iterable<String> Function() read,
) {
  final active = _active;
  return active == null
      ? read()
      : active.putIfAbsent(source, () => List.unmodifiable(read()));
}
