import 'package:flutter_agent_harness/context.dart';
import 'package:test/test.dart';

void main() {
  test('search pages applied model-visible items by kind and sequence', () {
    final search = historySearch(
      () => [
        {'type': 'runStarted', 'sequence': 1, 'message': 'find old'},
        {
          'type': 'inputReceived',
          'sequence': 2,
          'inputId': 'pending',
          'kind': 'steer',
          'text': 'find pending',
        },
        {
          'type': 'inputReceived',
          'sequence': 3,
          'inputId': 'used',
          'kind': 'steer',
          'text': 'find applied',
        },
        {
          'type': 'inputApplied',
          'sequence': 4,
          'inputId': 'used',
          'kind': 'steer',
          'text': 'find applied',
        },
        {
          'type': 'modelResponded',
          'sequence': 5,
          'kind': 'answer',
          'text': 'find assistant',
        },
      ],
    ).execute;
    final query = {
      'query': 'find',
      'kinds': ['user', 'steer'],
      'limit': 1,
    };
    final first = search(query);
    expect(first['matches'][0]['kind'], 'steer');
    expect(first['total'], 2);
    expect(first['matches'][0]['sequence'], 3);
    final second = search({...query, 'cursor': first['nextCursor']});
    expect(second['matches'][0]['sequence'], 1);
    expect(second['hasMore'], false);
    expect(
      () => search({
        'ref': {'sequence': 2},
      }),
      throwsA(anything),
    );
  });
}
