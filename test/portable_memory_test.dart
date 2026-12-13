import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleStore, ExampleDocuments;

void main() {
  test(
    'host partitions, replay receipts, revocation and approval recheck',
    () async {
      final docs = ExampleDocuments(), sessions = Sessions(ExampleStore());
      final id = await sessions.create(workspace: 'tenant');
      final memory = MemoryStore.stored(docs, namespace: 'app');
      final rules = Rules(docs, 'tenant');
      final gate = HarnessPolicy.hosted(
        PolicyOptions(storedRules: rules),
        'tenant',
      );
      final host = await memory.bind(sessions, id);
      final key = newId();
      Future<Json> remember() => host.invoke(
        'memory_remember',
        {'text': 'blue'},
        policy: gate,
        operation: key,
        approve: (_) async => true,
      );
      await remember();
      expect((await remember())['duplicate'], true);
      final other = await memory.bind(
        sessions,
        await sessions.create(workspace: 'tenant'),
      );
      Future<Json> recall(MemoryHost m) => m.invoke(
        'memory_recall',
        {'query': 'blue'},
        policy: gate,
        operation: newId(),
      );
      expect((await recall(other))['matches'], isEmpty);
      expect((await recall(host))['matches'], hasLength(1));
      await host.maintenance(policy: gate).compact();
      final rule = {
        'effect': 'deny',
        'scope': {'kind': 'any'},
      };
      await expectLater(
        host.invoke(
          'memory_remember',
          {'text': 'red'},
          policy: gate,
          operation: newId(),
          approve: (_) async {
            await rules.add(rule, 'deny');
            return true;
          },
        ),
        throwsA(isA<ToolFailure>()),
      );
      final row = (await rules.list()).single;
      await rules.revoke(row['ruleId'], 'undo');
      expect(await rules.list(), isEmpty);
      await gate.refresh('', {});
      expect((await recall(host))['matches'], hasLength(1));
    },
  );
}
