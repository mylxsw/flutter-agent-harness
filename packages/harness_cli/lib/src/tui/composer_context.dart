/// Pending input and local output owned by the current conversation.
class ComposerContext {
  final _output = <String>[];
  String queued = '';
  Object? _localTask;
  bool _acceptOutput = false;

  Object startLocalTask() {
    final task = Object();
    _localTask = task;
    _acceptOutput = true;
    return task;
  }

  void checkMemberSwitch() {
    if (_localTask != null) {
      throw const FormatException(
        'Wait for terminal output before switching agents.',
      );
    }
  }

  void finishLocalTask(Object task, {String? output}) {
    if (!identical(_localTask, task)) return;
    if (_acceptOutput && output != null) _output.add(output);
    _localTask = null;
  }

  String takeOutput() {
    final text = _output.join();
    _output.clear();
    return text;
  }

  void reset() {
    _output.clear();
    queued = '';
    _acceptOutput = false;
  }
}
