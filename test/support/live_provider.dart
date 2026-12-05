import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';

String? byteMismatch(List<int> expected, List<int> actual) {
  var offset = 0;
  while (offset < expected.length &&
      offset < actual.length &&
      expected[offset] == actual[offset]) {
    offset++;
  }
  if (offset == expected.length && offset == actual.length) return null;
  return 'First differing byte at offset $offset '
      '(expected ${expected.length} bytes, received ${actual.length}). '
      'Check the matched substring, replacement boundaries and final LF.';
}

String liveFailureSummary(File journal) {
  const kinds = {
    'authentication',
    'permission',
    'notFound',
    'invalidRequest',
    'protocol',
    'quotaExhausted',
    'rateLimited',
    'timeout',
    'stalled',
    'transient',
    'overloaded',
    'truncatedStream',
    'contextOverflow',
    'emptyResponse',
  };
  const names = {
    'read_file',
    'edit_file',
    'write_file',
    'list_dir',
    'search_text',
    'run_command',
    'ask_user',
  };
  const reasons = {
    'invalidArguments',
    'invalidCursor',
    'outsideWorkspace',
    'invalidRange',
    'invalidLimit',
    'ambiguousMatch',
    'noMatch',
    'noChange',
  };
  final facts = <String>{};
  try {
    for (final line in journal.readAsLinesSync()) {
      dynamic event;
      try {
        event = jsonDecode(line);
      } on FormatException {
        continue;
      }
      if (event is! Map) continue;
      switch (event['type']) {
        case 'runStarted':
          facts.clear();
        case 'modelAttemptFailed':
          final error = event['error'];
          if (error is! Map) break;
          final kind = kinds.contains(error['kind'])
              ? error['kind']
              : 'unclassified';
          final status = error['httpStatus'];
          final http = status is int && status >= 100 && status <= 599
              ? ' (HTTP $status)'
              : '';
          facts.add('modelAttemptFailed $kind$http');
        case 'toolFinished':
          final result = event['result'];
          if (result is! Map) break;
          final status = result['status'];
          if (!{
            'ok',
            'rejected',
            'denied',
            'conflict',
            'unavailable',
          }.contains(status))
            break;
          final name = names.contains(event['name']) ? event['name'] : 'tool';
          final reason = reasons.contains(result['reason'])
              ? ' ${result['reason']}'
              : '';
          facts.add('$name $status$reason');
        case 'runFinished':
          final status = event['status'];
          if ({
            'failed',
            'cancelled',
            'completed',
            'incomplete',
          }.contains(status)) {
            facts.add('runFinished $status');
          }
        case 'runPaused':
          facts.add('runPaused');
      }
    }
  } on FileSystemException {
    return 'No journal available.';
  } on FormatException {
    return 'Unreadable journal.';
  }
  return facts.isEmpty ? 'No classified events recorded.' : facts.join(', ');
}

void liveProvider(String provider, String credential) {
  test(
    '$provider reads and edits a disposable workspace through the native API',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/work')..createSync();
      final note = File('${work.path}/note.txt')
        ..writeAsStringSync('Status: draft\n');
      Future<ProcessResult> cli(List<String> args) => Process.run(
        Platform.resolvedExecutable,
        ['example/harness.dart', ...args, '--store', '${root.path}/store'],
      );
      final created = await cli(['new', '--workspace', work.path]);
      expect(created.exitCode, 0, reason: 'Could not create the test session.');
      final id = created.stdout.toString().trim();
      final run = await cli([
        'send',
        '--id',
        id,
        '--model',
        'live',
        '--provider',
        provider,
        '--stream',
        'on',
        '--decision',
        'approve',
        '--message',
        'Read note.txt. Use edit_file to replace draft with ready. Preserve the final LF and every other byte.',
      ]);
      final journal = File('${root.path}/store/$id/events.jsonl');
      final summary = liveFailureSummary(journal);
      expect(run.exitCode, 0, reason: summary);
      expect(
        byteMismatch(utf8.encode('Status: ready\n'), note.readAsBytesSync()),
        isNull,
        reason: summary,
      );
      final rows = journal.readAsLinesSync().map(jsonDecode);
      expect(
        rows
            .where(
              (r) =>
                  r['type'] == 'toolFinished' &&
                  r['name'] == 'edit_file' &&
                  r['result']['status'] == 'ok',
            )
            .length,
        1,
        reason: summary,
      );
    },
    tags: 'live',
    skip: (Platform.environment[credential] ?? '').isEmpty
        ? '$credential is absent'
        : false,
    timeout: const Timeout(Duration(minutes: 6)),
  );
}
