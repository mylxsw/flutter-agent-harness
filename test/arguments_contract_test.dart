import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:test/test.dart';

class BrokenArguments implements ModelClient {
  final String raw;
  List<Json>? followup;
  BrokenArguments(this.raw);
  @override
  String get adapter => 'fixture';
  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> tools,
    Cancellation cancel,
  ) async* {
    if (history.last['role'] == 'tool') {
      followup = history.toList();
      yield TextDelta(history.last['result']['reason']);
      yield AttemptCompleted('endTurn', 'stop');
      return;
    }
    yield CallFragment(0, raw, name: 'effect', id: 'call1');
    yield AttemptCompleted('toolUse', 'tool_use');
  }
}

void main() {
  test(
    'argument diagnostics truncate invalid JSON without splitting Unicode',
    () {
      final prefix = '{"n":"${'x' * 192}';
      final assembler = ResponseAssembler()
        ..add(CallFragment(0, '$prefix😀${'x' * 20}', name: 'effect'))
        ..add(AttemptCompleted('toolUse', 'tool_use'));
      expect(assembler.finish().calls.single.argumentsError, {
        'code': 'invalidJson',
        'raw': '$prefix…',
      });
    },
  );

  for (final (raw, code, detail) in [
    ('{"n":', 'invalidJson', 'Arguments are not valid JSON'),
    ('{}garbage', 'invalidJson', 'Arguments are not valid JSON'),
    ('[]', 'notAnObject', 'Arguments must be a JSON object'),
    ('{"n":0}', null, null),
  ]) {
    test('invalid arguments $raw return evidence without dispatch', () async {
      final log = MemoryLog();
      final status = await Run(
        log: log,
        client: BrokenArguments(raw),
        tools: {
          'effect': Tool(
            (_) => throw StateError('Unexpected effect'),
            schema: {
              'type': 'object',
              'properties': {
                'n': {'type': 'integer', 'minimum': 1},
              },
              'required': ['n'],
            },
          ),
        },
      ).execute('edit');
      expect(status, 'completed');
      expect(log.events.last['answer'], 'invalidArguments');
      expect(log.events.where((r) => r['type'] == 'toolStarted'), isEmpty);
      final proposal = log.events.singleWhere(
        (r) => r['type'] == 'toolProposed',
      );
      final result = log.events.singleWhere(
        (r) => r['type'] == 'toolFinished',
      )['result'];
      if (code == null) {
        expect(proposal['argumentsError'], isNull);
        expect(result['errors'], isNotEmpty);
        expect(result['rawArguments'], isNull);
      } else {
        expect(proposal['arguments'], isEmpty);
        expect(proposal['argumentsError'], {'code': code, 'raw': raw});
        expect(result['detail'], detail);
        expect(result['rawArguments'], raw);
      }
    });
  }

  test(
    'runtime redacts raw arguments before truncating and saving them',
    () async {
      const known = 'synthetic-"learned"-secret';
      const configured = 'synthetic-configured-key';
      final prefix = '{"n":${jsonEncode(known)},"bad":"';
      final padding = 'x' * (185 - prefix.length);
      final raw = '$prefix$padding$configured${'x' * 40}';
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final directory = SessionStore(
        Directory('${root.path}/state'),
      ).create(root);
      String redact(String text) => text.replaceAll(configured, '[redacted]');
      final log = await SessionWriter.open(directory, redact: redact);
      final observed = <Json>[];
      final client = BrokenArguments(raw);
      try {
        final status = await Run(
          log: log,
          client: client,
          observe: observed.add,
          redactCredentialEvidence: redact,
          evidenceCredentials: {known},
          tools: {'effect': Tool((_) => fail('Unexpected effect'))},
        ).execute('edit');
        expect(status, 'completed');
      } finally {
        log.close();
      }
      final events = Session.history(directory);
      final proposal = events.singleWhere((r) => r['type'] == 'toolProposed');
      final snippet = proposal['argumentsError']['raw'] as String;
      expect(
        snippet,
        startsWith('{"n":"[redacted]","bad":"$padding[redacted]'),
      );
      expect(snippet, endsWith('…'));
      expect(snippet.length, 200);
      final history = client.followup!;
      final toolResult = history.singleWhere(
        (r) => r['role'] == 'tool',
      )['result'];
      expect(toolResult['rawArguments'], snippet);
      expect(
        events.singleWhere((r) => r['type'] == 'toolFinished')['result'],
        toolResult,
      );
      expect(
        jsonEncode([...events, ...observed, ...history]),
        isNot(contains('synthetic-')),
      );
    },
  );
}
