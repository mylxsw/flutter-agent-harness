import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'support/live_provider.dart';

void main() {
  test(
    'an exact-byte mismatch reports its offset without printing file bytes',
    () {
      expect(byteMismatch([1, 2], [1, 2]), isNull);
      expect(byteMismatch([1, 2], [1]), contains('offset 1'));
      expect(byteMismatch([1, 2], [1, 2, 3]), contains('offset 2'));
      final message = byteMismatch(
        utf8.encode('Status: ready\n'),
        utf8.encode('Status: private-fixture-token\n'),
      );
      expect(message, contains('offset 8'));
      expect(message, isNot(contains('private-fixture-token')));
    },
  );
  test(
    'provider failure summary exposes only event categories and HTTP status',
    () {
      final dir = Directory.systemTemp.createTempSync();
      addTearDown(() => dir.deleteSync(recursive: true));
      final journal = File('${dir.path}/events.jsonl');
      void record(Map<String, Object?> row) => journal.writeAsStringSync(
        '${jsonEncode(row)}\n',
        mode: FileMode.append,
      );
      const secret = 'private-fixture-token';
      expect(liveFailureSummary(journal), contains('No journal'));
      record({
        'type': 'modelAttemptFailed',
        'error': {'kind': 'authentication', 'httpStatus': 401, 'body': secret},
      });
      record({'type': 'runFinished', 'status': 'failed', 'reason': secret});
      final summary = liveFailureSummary(journal);
      expect(summary, contains('authentication'));
      expect(summary, contains('HTTP 401'));
      expect(summary, contains('failed'));
      expect(summary, isNot(contains(secret)));
      record({'type': 'runStarted'});
      record({
        'type': 'modelAttemptFailed',
        'error': {'kind': secret, 'httpStatus': secret},
      });
      expect(liveFailureSummary(journal), isNot(contains(secret)));
      expect(liveFailureSummary(journal), isNot(contains('401')));
    },
  );
}
