import 'dart:io';
import 'package:flutter_agent_harness/durable.dart';
import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:test/test.dart';

class EditClient implements ModelClient {
  int requests = 0;
  @override
  String get adapter => 'fixture';
  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> tools,
    Cancellation cancel,
  ) async* {
    requests++;
    if (requests == 1) {
      yield CallFragment(
        0,
        '{"path":"new.txt","content":"hello"}',
        name: 'write_file',
        id: 'write',
      );
      yield UsageReported({'inputTokens': 15000, 'outputTokens': 10});
      yield AttemptCompleted('toolUse', 'tool_use');
    } else {
      expect(history.last['role'], 'tool');
      yield TextDelta('Done');
      yield AttemptCompleted('endTurn', 'stop');
    }
  }
}

void main() {
  test(
    'a usage overrun checkpoints unstarted calls before they can write',
    () async {
      final root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      final work = Directory('${root.path}/work')..createSync();
      final store = SessionStore(Directory('${root.path}/store'));
      final session = DurableSession(store.create(work), store: store),
          client = EditClient();
      final first = await session.submit(
        'initial',
        'create a file',
        null,
        (_) async => true,
        client: client,
        tokenBudget: 12000,
        outputReserve: 256,
      );
      expect(first.code, 7);
      final file = File('${work.path}/new.txt');
      expect(file.existsSync(), isFalse);
      expect(
        session.transcript.pause!['checkpoint']['next']['kind'],
        'toolCalls',
      );
      final resumed = await session.submit(
        'resume',
        '',
        null,
        (_) async => true,
        client: client,
        resume: true,
        addTokens: 10000,
      );
      expect(resumed.code, 0);
      expect(client.requests, 2);
      expect(file.readAsStringSync(), 'hello');
      expect(
        session.transcript.events.where((e) => e['type'] == 'toolStarted'),
        hasLength(1),
      );
      final duplicate = await session.submit(
        'resume',
        '',
        null,
        (_) async => true,
        client: client,
        resume: true,
        addTokens: 10000,
      );
      expect(duplicate.duplicate, isTrue);
      expect(client.requests, 2);
    },
  );
}
