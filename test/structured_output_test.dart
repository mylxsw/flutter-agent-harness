import 'dart:async';
import 'dart:convert';

import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';

const _schema = {
  r'$schema': 'https://json-schema.org/draft/2020-12/schema',
  r'$defs': {
    'code': {'type': 'string', 'pattern': r'^[A-Z]{3}$', 'minLength': 3},
  },
  'type': 'object',
  'properties': {
    'code': {r'$ref': r'#/$defs/code'},
    'email': {'type': 'string', 'format': 'email'},
  },
  'required': ['code', 'email'],
  'additionalProperties': false,
};

const _valid = '{"code":"ABC","email":"reader@example.com"}';

final class _Model implements ModelClient {
  _Model(this.respond);

  final Stream<ModelDelta> Function(List<Json>, Map<String, Json>, Cancellation)
  respond;

  @override
  String get adapter => 'fixture';

  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) => respond(history, schemas, cancel);
}

final class _CountingModel extends _Model implements TokenCounter {
  _CountingModel(this.count) : super((_, _, _) => answer(_valid));

  final Future<int?> Function(Cancellation) count;

  @override
  Future<int?> countInput(
    List<Json> messages,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) => count(cancel);
}

Stream<ModelDelta> answer(String text, {String stop = 'endTurn'}) async* {
  yield TextDelta(text);
  yield AttemptCompleted(stop, stop);
}

Matcher failure(StructuredFailureKind kind, String reason) =>
    isA<StructuredFailure<Object?>>()
        .having((failure) => failure.kind, 'kind', kind)
        .having((failure) => failure.reason, 'reason', reason);

void main() {
  test('validates local refs, pattern, formats, and schema snapshots', () {
    final fields = Map<String, Object?>.of(_schema);
    final schema = OutputSchema(fields);
    fields['required'] = [];
    expect(schema.decode(_valid), jsonDecode(_valid));
    for (final candidate in [
      '{"code":"abc","email":"reader@example.com"}',
      '{"code":"ABC","email":"no-at-symbol"}',
      '{"code":"ABC","email":"reader@example.com","extra":0}',
      '{"code":"ABC"}',
      '[]',
      'null',
      '```json\n$_valid\n```',
      '$_valid\n{}',
    ]) {
      expect(() => schema.decode(candidate), throwsFormatException);
    }
    expect(() => OutputSchema(true).decode('1e400'), throwsFormatException);
    expect(() => OutputSchema(false).decode('null'), throwsFormatException);
    expect(OutputSchema(true).decode('null'), isNull);
  });

  test('the SDK enforces both numeric bounds in either direction', () async {
    for (final (schema, rejected, accepted) in [
      ({'minimum': 10, 'exclusiveMinimum': 0}, '5', '10'),
      ({'minimum': 0, 'exclusiveMinimum': 10}, '10', '11'),
      ({'maximum': 10, 'exclusiveMaximum': 20}, '15', '10'),
      ({'maximum': 20, 'exclusiveMaximum': 10}, '10', '9'),
    ]) {
      for (final (text, valid) in [(rejected, false), (accepted, true)]) {
        final result = await generateStructured(
          'extract',
          client: _Model((_, _, _) => answer(text)),
          schema: schema,
          maxOutputRepairs: 0,
        );
        expect(
          result,
          valid
              ? isA<StructuredSuccess<Object?>>()
              : failure(StructuredFailureKind.validation, 'answerValidation'),
        );
      }
    }
  });

  test('formats are asserted inside combinators and referenced branches', () {
    const email = {'type': 'string', 'format': 'email'};
    const dialect = {
      r'$schema': 'https://json-schema.org/draft/2020-12/schema',
    };
    for (final keyword in ['anyOf', 'oneOf']) {
      final schema = OutputSchema({
        ...dialect,
        r'$defs': {'email': email},
        keyword: [
          {r'$ref': r'#/$defs/email'},
          {'type': 'null'},
        ],
      });
      expect(schema.decode('null'), isNull);
      expect(schema.decode('"reader@example.com"'), 'reader@example.com');
      expect(() => schema.decode('"invalid"'), throwsFormatException);
    }
    final all = OutputSchema({
      ...dialect,
      'allOf': [
        email,
        {'minLength': 3},
      ],
    });
    expect(() => all.decode('"invalid"'), throwsFormatException);
    final not = OutputSchema({...dialect, 'not': email});
    expect(not.decode('"invalid"'), 'invalid');
    expect(() => not.decode('"reader@example.com"'), throwsFormatException);
    final conditional = OutputSchema({
      ...dialect,
      'if': email,
      'then': {'const': 'reader@example.com'},
      'else': {'const': 'invalid'},
    });
    expect(conditional.decode('"invalid"'), 'invalid');
    expect(
      () => conditional.decode('"other@example.com"'),
      throwsFormatException,
    );
    final contains = OutputSchema({...dialect, 'contains': email});
    expect(() => contains.decode('["invalid"]'), throwsFormatException);
  });

  test('decimal multipleOf uses exact base-10 divisibility', () {
    final schema = OutputSchema({
      'oneOf': [
        {'type': 'number', 'multipleOf': 0.1},
        {'type': 'null'},
      ],
    });
    expect(schema.decode('0.3'), 0.3);
    expect(schema.decode('-3e-1'), -0.3);
    expect(schema.decode('null'), isNull);
    expect(() => schema.decode('0.30000000000000004'), throwsFormatException);
    expect(() => schema.decode('0.31'), throwsFormatException);
    expect(OutputSchema({'multipleOf': 1e-100}).decode('3e-100'), 3e-100);
  });

  test('nested arrays cannot contribute annotations to the outer array', () {
    const draft = {r'$schema': 'https://json-schema.org/draft/2020-12/schema'};
    final prefix = {
      'prefixItems': [
        {'items': true},
      ],
    };
    for (final applicator in [
      prefix,
      {
        'allOf': [prefix],
      },
      {
        'contains': {
          'type': 'array',
          'items': {'type': 'integer'},
        },
      },
    ]) {
      final schema = OutputSchema({
        ...draft,
        ...applicator,
        'unevaluatedItems': false,
      });
      expect(schema.decode('[[1,2]]'), [
        [1, 2],
      ]);
      expect(() => schema.decode('[[1,2],3]'), throwsFormatException);
    }
    final nested = OutputSchema({
      ...draft,
      'prefixItems': [
        {
          'prefixItems': [true],
          'unevaluatedItems': false,
        },
      ],
      'unevaluatedItems': false,
    });
    expect(nested.decode('[[1]]'), [
      [1],
    ]);
    expect(() => nested.decode('[[1,2]]'), throwsFormatException);
    expect(() => nested.decode('[[1],2]'), throwsFormatException);
  });

  test('nested properties cannot annotate slash-delimited sibling names', () {
    const draft = {r'$schema': 'https://json-schema.org/draft/2020-12/schema'};
    const object = {
      'properties': {
        'a': {
          'properties': {'b': true},
          'unevaluatedProperties': false,
        },
      },
    };
    for (final rules in [
      object,
      {
        'allOf': [object],
      },
    ]) {
      final schema = OutputSchema({
        ...draft,
        ...rules,
        'unevaluatedProperties': false,
      });
      expect(schema.decode('{"a":{"b":1}}'), {
        'a': {'b': 1},
      });
      expect(
        () => schema.decode('{"a":{"b":1},"a/b":2}'),
        throwsFormatException,
      );
      expect(() => schema.decode('{"a":{"unknown":1}}'), throwsFormatException);
    }
    final annotated = OutputSchema({
      ...draft,
      'allOf': [
        {
          'unevaluatedProperties': {'type': 'integer'},
        },
      ],
      'unevaluatedProperties': false,
    });
    expect(annotated.decode('{"a/b":1}'), {'a/b': 1});
  });

  test('percent-encoded pointers resolve the decoded key exactly once', () {
    const draft = {r'$schema': 'https://json-schema.org/draft/2020-12/schema'};
    for (final includeAlias in [false, true]) {
      final schema = OutputSchema({
        ...draft,
        r'$defs': {
          'a b/c': {'minimum': 10},
          if (includeAlias) 'a%20b/c': {'minimum': 0},
        },
        r'$ref': r'#/$defs/a%20b~1c',
      });
      expect(schema.decode('10'), 10);
      expect(() => schema.decode('5'), throwsFormatException);
    }
    final literalPercent = OutputSchema({
      ...draft,
      r'$defs': {
        'a b/c': {'minimum': 0},
        'a%20b/c': {'minimum': 10},
      },
      r'$ref': r'#/$defs/a%2520b~1c',
    });
    expect(literalPercent.decode('10'), 10);
    expect(() => literalPercent.decode('5'), throwsFormatException);
  });

  test(
    'encoded pointer separators resolve during compilation and validation',
    () {
      const draft = {
        r'$schema': 'https://json-schema.org/draft/2020-12/schema',
      };
      for (final reference in [
        r'#/$defs/x',
        r'#/$defs%2Fx',
        r'#%2F$defs%2Fx',
      ]) {
        final schema = OutputSchema({
          ...draft,
          r'$defs': {
            'x': {'minimum': 10},
          },
          'properties': {
            'value': {r'$ref': reference},
          },
        });
        expect(schema.decode('{"value":10}'), {'value': 10});
        expect(() => schema.decode('{"value":5}'), throwsFormatException);
        expect(schema.json, contains(reference));
      }
      final literal = OutputSchema({
        ...draft,
        'const': {r'$ref': r'#%2F$defs%2Fx'},
      });
      expect(literal.decode(r'{"$ref":"#%2F$defs%2Fx"}'), {
        r'$ref': r'#%2F$defs%2Fx',
      });
    },
  );

  test('escaped pointer tokens select the decoded schema key', () {
    const draft = {r'$schema': 'https://json-schema.org/draft/2020-12/schema'};
    const defs = {
      r'$defs': {
        'a/b': {'minimum': 10},
        'a~1b': {'minimum': 0},
      },
    };
    final escapedSlash = OutputSchema({
      ...draft,
      ...defs,
      r'$ref': r'#/$defs/a~1b',
    });
    expect(escapedSlash.decode('10'), 10);
    expect(() => escapedSlash.decode('5'), throwsFormatException);
    final escapedTilde = OutputSchema({
      ...draft,
      ...defs,
      r'$ref': r'#/$defs/a~01b',
    });
    expect(escapedTilde.decode('5'), 5);
    expect(() => escapedTilde.decode('-1'), throwsFormatException);
    final relative = OutputSchema({
      ...draft,
      r'$id': 'https://schemas.example.test/root',
      r'$defs': {
        'nested': {r'$id': 'child', ...defs},
      },
      r'$ref': r'child#/$defs/a%7E1b',
    });
    expect(relative.decode('10'), 10);
    expect(() => relative.decode('5'), throwsFormatException);
  });

  test('distinct dynamic references can chain at the same instance', () {
    final schema = OutputSchema({
      r'$schema': 'https://json-schema.org/draft/2020-12/schema',
      r'$id': 'https://schemas.example.test/chain',
      r'$dynamicRef': '#intermediate',
      r'$defs': {
        'intermediate': {
          r'$dynamicAnchor': 'intermediate',
          r'$dynamicRef': '#number',
        },
        'number': {
          r'$dynamicAnchor': 'number',
          'type': 'number',
          'minimum': 10,
        },
      },
    });
    expect(schema.decode('10'), 10);
    expect(() => schema.decode('5'), throwsFormatException);
  });

  test(
    'number tokens that round or underflow cannot satisfy an exact schema',
    () async {
      final schema = OutputSchema({'multipleOf': 0.1});
      for (final value in ['0.30000000000000001', '1e-400']) {
        final result = await generateStructured(
          'extract',
          client: _Model((_, _, _) => answer(value)),
          schema: schema,
          maxOutputRepairs: 0,
        );
        expect(
          result,
          failure(StructuredFailureKind.validation, 'answerValidation'),
        );
        expect(
          (result as StructuredFailure).detail,
          contains('precision loss'),
        );
      }
      expect(schema.decode('3.0000e-1'), 0.3);
      expect(schema.decode('-0e-400'), 0.0);
      expect(
        OutputSchema.parse(
          jsonEncode(['0.30000000000000001', 'quote "1e-400']),
        ),
        ['0.30000000000000001', 'quote "1e-400'],
      );
      expect(
        () => OutputSchema.parse('{"number":1e-400}'),
        throwsFormatException,
      );
    },
  );

  test(
    'whole-number tokens are checked against their actual integral value',
    () async {
      const intended = 1000000000000000100;
      const actual = 1000000000000000128;
      for (final spec in [
        {'const': actual},
        {'minimum': actual},
        {'multipleOf': 128},
      ]) {
        final result = await generateStructured(
          'extract',
          client: _Model((_, _, _) => answer('1000000000000000100.0')),
          schema: spec,
          maxOutputRepairs: 0,
        );
        expect(
          result,
          failure(StructuredFailureKind.validation, 'answerValidation'),
        );
        expect(
          (result as StructuredFailure).detail,
          contains('precision loss'),
        );
        expect(OutputSchema(spec).decode('1000000000000000128.0'), actual);
      }
      expect(OutputSchema({'const': intended}).decode('$intended'), intended);
    },
  );

  test(
    'exact mixed numeric constraints distinguish neighboring whole numbers',
    () {
      const lower = 1000000000000000100;
      const higher = '1000000000000000128.0';
      for (final spec in [
        {'const': lower},
        {'maximum': lower},
        {'exclusiveMinimum': lower + 28},
      ]) {
        expect(() => OutputSchema(spec).decode(higher), throwsFormatException);
      }
      expect(
        () => OutputSchema({
          'enum': [
            [lower],
          ],
        }).decode('[$higher]'),
        throwsFormatException,
      );
      expect(
        OutputSchema({'uniqueItems': true}).decode('[$lower,$higher]'),
        hasLength(2),
      );
    },
  );

  test('invalid and unresolved schemas fail before model dispatch', () async {
    final model = _Model((_, _, _) => throw StateError('unexpected dispatch'));
    for (final schema in [
      [],
      {'type': 'bad-type'},
      {r'$ref': 'https://example.invalid/schema'},
      {r'$schema': 'https://example.invalid/vocabulary'},
    ]) {
      expect(
        await generateStructured('extract', client: model, schema: schema),
        failure(StructuredFailureKind.invalidSchema, 'invalidSchema'),
      );
    }
  });

  test(
    'public API returns typed and raw results, including JSON null',
    () async {
      final model = _Model((_, _, _) => answer(_valid));
      final typed = await generateStructured(
        'extract',
        client: model,
        schema: _schema,
        decode: (json) => (json as Json)['code'] as String,
      );
      switch (typed) {
        case StructuredSuccess<String>(:final value):
          expect(value, 'ABC');
        case StructuredFailure<String>():
          fail('Expected successful typed extraction');
      }
      final raw = await generateStructured(
        'extract',
        client: model,
        schema: _schema,
      );
      expect(
        raw,
        isA<StructuredSuccess<Object?>>().having(
          (output) => output.value,
          'value',
          jsonDecode(_valid),
        ),
      );
      expect(
        await generateStructured(
          'extract the missing value',
          client: _Model((_, _, _) => answer('null')),
          schema: {'type': 'null'},
        ),
        isA<StructuredSuccess<Object?>>().having(
          (r) => r.value,
          'value',
          isNull,
        ),
      );
    },
  );

  test(
    'custom model uses tools, then bounded schema feedback and decoder',
    () async {
      var requests = 0, executions = 0, decodes = 0;
      final model = _Model((history, tools, _) async* {
        expect(tools, contains('lookup'));
        final user = history.firstWhere((row) => row['role'] == 'user');
        expect(user['text'], contains('JSON Schema'));
        switch (++requests) {
          case 1:
            yield CallFragment(0, '{}', name: 'lookup', id: 'lookup-1');
            yield AttemptCompleted('toolUse', 'toolUse');
          case 2:
            expect(history.last['result'], containsPair('code', 'ABC'));
            yield* answer(
              '{"code":"rejected-answer","email":"reader@example.com"}',
            );
          case 3:
            expect(user['text'], contains('Check schema paths'));
            expect(jsonEncode(history), isNot(contains('rejected-answer')));
            yield* answer(_valid);
        }
      });
      final result = await generateStructured(
        'extract',
        client: model,
        schema: _schema,
        tools: {
          'lookup': Tool((_) {
            executions++;
            return {'code': 'ABC'};
          }),
        },
        decode: (json) {
          decodes++;
          return (json as Json)['code'] as String;
        },
      );
      expect(
        result,
        isA<StructuredSuccess<String>>().having((r) => r.value, 'value', 'ABC'),
      );
      expect((requests, executions, decodes), (3, 1, 1));
    },
  );

  test(
    'exhausted repairs publish no rejected text or decoder invocation',
    () async {
      var requests = 0;
      final model = _Model((_, _, _) {
        requests++;
        return answer('rejected-answer');
      });
      final log = MemoryLog();
      final status = await Run(
        client: model,
        log: log,
        outputSchema: OutputSchema(_schema),
        maxOutputRepairs: 1,
        onDelta: (_) => fail('Unvalidated output reached the display'),
      ).execute('extract');
      expect(status, 'failed');
      expect(requests, 2);
      expect(log.events.last, containsPair('reason', 'answerValidation'));
      expect(jsonEncode(log.events), isNot(contains('rejected-answer')));
      final result = await generateStructured<String>(
        'extract',
        client: model,
        schema: _schema,
        maxTurns: 1,
        decode: (_) => fail('Unvalidated output reached the decoder'),
      );
      expect(
        result,
        failure(StructuredFailureKind.validation, 'answerValidation'),
      );
      expect(requests, 3);
    },
  );

  test(
    'decoder exceptions become typed failures with no raw diagnostics',
    () async {
      final result = await generateStructured<String>(
        'extract',
        client: _Model((_, _, _) => answer(_valid)),
        schema: _schema,
        decode: (_) => throw StateError('decoder-specific data'),
      );
      expect(result, failure(StructuredFailureKind.decoding, 'decoderFailed'));
      expect((result as StructuredFailure).detail, isNull);
    },
  );

  test(
    'a missing terminal frame cannot authorize syntactically valid JSON',
    () async {
      final result = await generateStructured(
        'extract',
        client: _Model((_, _, _) => Stream.value(TextDelta(_valid))),
        schema: _schema,
        maxOutputRepairs: 0,
      );
      expect(
        result,
        failure(StructuredFailureKind.incomplete, 'truncatedStream'),
      );
    },
  );

  test(
    'cancellation releases an idle model subscription before any repair',
    () async {
      final started = Completer<void>(), stopped = Completer<void>();
      final stream = StreamController<ModelDelta>(
        onListen: started.complete,
        onCancel: stopped.complete,
      );
      addTearDown(stream.close);
      var attempts = 0;
      final cancel = Cancellation();
      final pending = generateStructured(
        'extract',
        client: _Model((_, _, _) {
          attempts++;
          return stream.stream;
        }),
        schema: _schema,
        cancellation: cancel,
      );
      await started.future;
      stream.add(TextDelta(_valid));
      cancel.cancel();
      expect(
        await pending,
        failure(StructuredFailureKind.cancelled, 'cancelled'),
      );
      await stopped.future.timeout(const Duration(seconds: 1));
      expect(attempts, 1);
    },
  );

  test('cancellation and deadline bound provider token counting', () async {
    final started = Completer<void>(), stopped = Completer<void>();
    final cancel = Cancellation();
    final model = _CountingModel((request) async {
      started.complete();
      await request.signal;
      stopped.complete();
      return null;
    });
    final pending = generateStructured(
      'extract',
      client: model,
      schema: _schema,
      cancellation: cancel,
    );
    await started.future;
    cancel.cancel();
    expect(
      await pending,
      failure(StructuredFailureKind.cancelled, 'cancelled'),
    );
    await stopped.future;
    final deadline = await generateStructured(
      'extract',
      client: _CountingModel((request) async {
        await request.signal;
        return null;
      }),
      schema: _schema,
      deadline: DateTime.now().add(const Duration(milliseconds: 30)),
    );
    expect(deadline, failure(StructuredFailureKind.limit, 'deadline'));
  });

  test('budget admission and actual usage apply across all attempts', () async {
    var attempts = 0;
    final model = _Model((_, _, _) async* {
      attempts++;
      yield UsageReported({'inputTokens': 180, 'outputTokens': 19});
      yield* answer('{"code":"wrong"}');
    });
    for (final (budget, expectedAttempts) in [(1, 0), (200, 1)]) {
      expect(
        await generateStructured(
          'extract',
          client: model,
          schema: _schema,
          tokenBudget: budget,
          outputReserve: 10,
        ),
        failure(StructuredFailureKind.limit, 'tokenBudget'),
      );
      expect(attempts, expectedAttempts);
    }
    final overrun = _Model((_, _, _) async* {
      yield UsageReported({'inputTokens': 200, 'outputTokens': 1});
      yield* answer(_valid);
    });
    expect(
      await generateStructured(
        'extract',
        client: overrun,
        schema: _schema,
        tokenBudget: 200,
        outputReserve: 10,
      ),
      failure(StructuredFailureKind.limit, 'tokenBudget'),
    );
  });

  test('output reservation shortfall skips provider token counting', () async {
    final result = await generateStructured(
      'extract',
      client: _CountingModel((_) => fail('Budget cannot admit a request')),
      schema: _schema,
      tokenBudget: 9,
      outputReserve: 10,
    );
    expect(result, failure(StructuredFailureKind.limit, 'tokenBudget'));
  });

  test(
    'output repair cannot replay a previously dispatched write ID',
    () async {
      var attempts = 0, effects = 0, approvals = 0;
      final result = await generateStructured(
        'extract',
        client: _Model((_, _, _) async* {
          if (++attempts == 2) {
            yield* answer('invalid answer');
          } else {
            yield CallFragment(0, '{}', name: 'record', id: 'write-1');
            yield AttemptCompleted('toolUse', 'toolUse');
          }
        }),
        tools: {
          'record': Tool(
            (_) => {'effect': ++effects},
            diff: (_) => 'add record',
          ),
        },
        approve: (_) async {
          approvals++;
          return true;
        },
        schema: _schema,
      );
      expect(
        result,
        failure(StructuredFailureKind.runFailed, 'replayedToolCall'),
      );
      expect((attempts, effects, approvals), (3, 1, 1));
    },
  );

  Json checkpointCall(String id, String providerId) => {
    'toolCallId': id,
    'providerId': providerId,
    'name': 'record',
    'arguments': {'id': id},
  };
  final priorCall = checkpointCall('prior', 'c1');
  const receipt = <String, Object?>{
    'status': 'ok',
    'value': 'already recorded',
  };
  final priorResult = {'role': 'tool', ...priorCall, 'result': receipt};

  for (final (name, checkpoint, history, receipts) in [
    (
      'two pending checkpoint calls',
      [checkpointCall('first', 'c1'), checkpointCall('second', 'c1')],
      <Json>[],
      <String, Json>{},
    ),
    (
      'a pending checkpoint call and its historical provider ID',
      [checkpointCall('pending', 'c1')],
      [
        priorResult,
        {'role': 'user', 'text': 'Continue after the previous write'},
      ],
      <String, Json>{},
    ),
    (
      'a pending checkpoint call and a later recorded result',
      [checkpointCall('pending', 'c1'), priorCall],
      <Json>[],
      <String, Json>{'prior': receipt},
    ),
  ]) {
    test('structured resume rejects replay across $name', () async {
      var approvals = 0, effects = 0, requests = 0;
      final log = MemoryLog();
      final status = await Run(
        log: log,
        resumed: true,
        history: history,
        checkpointCalls: checkpoint,
        completedCalls: receipts,
        outputSchema: OutputSchema(_schema),
        client: _Model((_, _, _) {
          requests++;
          return answer(_valid);
        }),
        tools: {
          'record': Tool((_) => {'effect': ++effects}, diff: (_) => 'record'),
        },
        approve: (_) async {
          approvals++;
          return true;
        },
      ).execute('');
      expect(status, 'failed');
      expect(log.events.last, containsPair('reason', 'replayedToolCall'));
      expect((approvals, effects, requests), (0, 0, 0));
    });
  }

  test(
    'structured resume recovers a receipt and dispatches a distinct call',
    () async {
      final log = MemoryLog(), effects = <String>[];
      var approvals = 0;
      final pending = checkpointCall('pending', 'c2');
      final status = await Run(
        log: log,
        resumed: true,
        checkpointCalls: [priorCall, pending],
        completedCalls: {'prior': receipt},
        outputSchema: OutputSchema(_schema),
        client: _Model((history, _, _) {
          final results = history.where((row) => row['role'] == 'tool');
          expect(results.first['result'], receipt);
          expect(results.last['toolCallId'], 'pending');
          return answer(_valid);
        }),
        tools: {
          'record': Tool((args) {
            effects.add(args['id'] as String);
            return {'status': 'ok'};
          }, diff: (_) => 'record'),
        },
        approve: (_) async {
          approvals++;
          return true;
        },
      ).execute('');
      expect(status, 'completed');
      expect(approvals, 1);
      expect(effects, ['pending']);
      expect(
        log.events.where((row) => row['recovered'] == true).single['result'],
        receipt,
      );
    },
  );

  test('a pending local approval expires and ignores late allow', () async {
    final requested = Completer<void>();
    final decision = Completer<bool>();
    var effects = 0;
    final result = generateStructured(
      'extract',
      client: _Model((_, _, _) async* {
        yield CallFragment(0, '{}', name: 'record', id: 'write-1');
        yield AttemptCompleted('toolUse', 'toolUse');
      }),
      tools: {
        'record': Tool((_) => {'effect': ++effects}, diff: (_) => 'add record'),
      },
      approve: (_) {
        requested.complete();
        return decision.future;
      },
      schema: _schema,
      deadline: DateTime.now().add(const Duration(milliseconds: 250)),
    );
    await requested.future.timeout(const Duration(seconds: 2));
    expect(
      await result.timeout(const Duration(seconds: 2)),
      failure(StructuredFailureKind.limit, 'deadline'),
    );
    decision.complete(true);
    await Future<void>.delayed(Duration.zero);
    expect(effects, 0);
  });

  test('tool calls cannot cycle beyond the turn limit', () async {
    var calls = 0;
    final model = _Model((_, _, _) async* {
      yield CallFragment(0, '{}', name: 'lookup', id: 'look-${calls + 1}');
      yield AttemptCompleted('toolUse', 'toolUse');
    });
    final result = await generateStructured(
      'extract',
      client: model,
      schema: _schema,
      tools: {
        'lookup': Tool((_) => {'call': ++calls}),
      },
      maxTurns: 2,
    );
    expect(result, failure(StructuredFailureKind.limit, 'maxTurns'));
    expect(calls, 2);
  });
}
