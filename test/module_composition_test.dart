import 'dart:io';
import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleDocuments, ExampleStore;
import 'graph_test.dart' show plan, policy;

void main() {
  late Directory root, work;
  late String scope;
  setUp(() {
    root = Directory.systemTemp.createTempSync('composition-');
    work = Directory('${root.path}/work')..createSync();
    scope = work.resolveSymbolicLinksSync();
  });
  tearDown(() => root.deleteSync(recursive: true));

  for (final only in ['session', 'rules', 'memory', 'all']) {
    test('independent adapter replacement $only', () async {
      final documents = ExampleDocuments();
      final sessions = Sessions(ExampleStore());
      final files = SessionStore(Directory('${root.path}/sessions'));
      final hosted = only == 'session' || only == 'all';
      final location = hosted ? null : files.create(work);
      final id = location == null
          ? await sessions.create(workspace: scope)
          : location.uri.pathSegments.where((x) => x.isNotEmpty).last;
      final memory = only == 'memory' || only == 'all'
          ? MemoryStore.stored(documents, namespace: 'docs')
          : MemoryStore(Directory('${root.path}/private'));
      Future<MemoryHost> open() async => hosted
          ? await memory.bind(sessions, id)
          : memory.session(files, work, id);
      final rules = only == 'rules' || only == 'all'
          ? Rules(documents, scope)
          : null;
      final gate = HarnessPolicy.hosted(
        PolicyOptions(storedRules: rules),
        scope,
      );
      final host = await open();
      await host.invoke(
        'memory_remember',
        {'text': 'sky blue'},
        policy: gate,
        operation: newId(),
        approve: (_) async => true,
      );
      final again = await open();
      Future<Json> recall() => again.invoke(
        'memory_recall',
        {'query': 'blue'},
        policy: gate,
        operation: newId(),
      );
      expect((await recall())['matches'], hasLength(1));
      await again.maintenance(policy: gate).compact();
      if (rules != null) {
        await rules.add({
          'effect': 'deny',
          'scope': {'kind': 'any'},
        }, newId());
        await expectLater(
          recall(),
          throwsA(
            isA<ToolFailure>().having(
              (e) => e.reason,
              'reason',
              'memoryDenied',
            ),
          ),
        );
      }
    });
  }
  for (final hostedGraph in [true, false]) {
    test(
      'graph and worker memory have independent backends hostedGraph=$hostedGraph',
      () async {
        final db = ExampleStore();
        final memory = hostedGraph
            ? MemoryStore(Directory('${root.path}/private'))
            : MemoryStore.stored(ExampleDocuments(), namespace: 'notes');
        final config = GraphMemory.bySessionId(
          memory,
          scope,
          {'read'},
          policyFor: (role, id) => HarnessPolicy.hosted(
            PolicyOptions(
              role: role,
              storedRules: Rules(ExampleDocuments(), scope),
            ),
            scope,
          ),
          approve: (_, _) async => true,
        );
        var calls = 0;
        final workers = <String, GraphWorker>{
          'read': (work) async {
            calls++;
            await work.memory!.invoke('memory_remember', {
              'text': 'note ${work.task}',
            });
            final value = await work.memory!.invoke('memory_recall', {
              'query': 'note',
            });
            expect(value['matches'], hasLength(1));
            return {'report': work.task};
          },
          'join': (work) async => {'out': work.inputs.values.join()},
        };
        GraphStore open() => hostedGraph
            ? GraphStore.stored(db, policy, workers, memory: config)
            : GraphStore(
                Directory('${root.path}/graphs'),
                policy,
                workers,
                memory: config,
              );
        final result = await open().runPlan('mix', plan(snapshot: false));
        expect(result['state'], 'completed');
        expect(await open().resume('mix'), result);
        expect(calls, 2);
      },
    );
  }
}
