import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/graph.dart';
import 'package:flutter_agent_harness/graph_io.dart';
import 'package:flutter_agent_harness/memory.dart';
import 'package:flutter_agent_harness/policy_host.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:flutter_agent_harness/workspace.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

Matcher failure(String code) =>
    throwsA(isA<ToolFailure>().having((e) => e.reason, 'reason', code));

void main() {
  late Directory root, work, sessionDir;
  late SessionStore sessions;
  late MemoryStore store;
  late String session;

  setUp(() {
    root = Directory.systemTemp.createTempSync('harness-memory-');
    work = Directory(p.join(root.path, 'work'))..createSync();
    sessions = SessionStore(Directory(p.join(root.path, 'sessions')));
    sessionDir = sessions.create(work);
    session = p.basename(sessionDir.path);
    store = MemoryStore(Directory(p.join(root.path, 'memory')));
  });
  tearDown(() => root.deleteSync(recursive: true));

  HarnessPolicy base(String role, {Future<void> Function(Json)? check}) =>
      createPolicy(
        PolicyOptions(role: role),
        Workspace(work),
        sessions.directory,
        sessionDir,
        [],
        (_) {},
        check: check,
      );

  Future<Json> call(
    MemoryHost host,
    String name,
    Json args, {
    String? operation,
    HarnessPolicy? policy,
    Future<bool> Function(MemoryApproval)? approve,
  }) => host.invoke(
    'memory_$name',
    args,
    policy: MemoryPolicy(host, policy ?? base(host.role)),
    operation: operation ?? newId(),
    approve: approve ?? (_) async => true,
  );

  group('host memory', () {
    test(
      'binds approval, checks the role, and hides tools from models',
      () async {
        final host = store.session(sessions, work, session);
        final gate = base('coding');
        final tool = host.tools['memory_remember']!;
        expect(tool.meta!.visibility, ToolVisibility.host);
        expect(
          tool.start!({
            'text': 'private',
          }, ToolContext(Cancellation(), (_, _) {})),
          failure('memoryHostRequired'),
        );
        expect(
          () => tool.execute({'text': 'private'}),
          failure('memoryHostRequired'),
        );
        final journal = MemoryLog();
        await Run(
          log: journal,
          tools: host.tools,
          model: (history, schemas) async {
            expect(schemas, isEmpty);
            if (history.last['role'] == 'user') {
              return Reply.call('memory_recall', {'query': 'private'});
            }
            expect(history.last['result'], {'status': 'unavailable'});
            return Reply.answer('done');
          },
        ).execute('probe');
        final reader = store.session(sessions, work, session, role: 'reviewer');
        await expectLater(
          call(
            reader,
            'remember',
            {'text': 'private'},
            approve: (_) async {
              fail('A read-only role reached approval');
            },
          ),
          failure('memoryDenied'),
        );
        expect(reader.maintenance, failure('memoryDenied'));
        await expectLater(
          call(host, 'recall', {'query': 'private', 'workspace': '/elsewhere'}),
          failure('invalidMemoryArguments'),
        );
        await expectLater(
          call(host, 'remember', {
            'text': 'private',
          }, approve: (_) async => false),
          failure('memoryDenied'),
        );
        await expectLater(
          call(
            host,
            'remember',
            {'text': 'private'},
            policy: gate,
            approve: (audit) async {
              expect(jsonEncode(audit.metadata), isNot(contains('private')));
              expect(audit.arguments, {'text': 'private'});
              gate.tier = 'yolo';
              return true;
            },
          ),
          failure('staleMemoryApproval'),
        );
        await expectLater(
          call(
            host,
            'remember',
            {'text': 'private'},
            policy: base(
              'coding',
              check: (_) async {
                gate.rules!.add({
                  'role': 'coding',
                  'effect': 'deny',
                  'tool': 'memory_remember',
                  'scope': {'kind': 'any'},
                }, newId());
              },
            ),
          ),
          failure('memoryDenied'),
        );
        expect(store.directory.existsSync(), isFalse);
        expect(await call(reader, 'recall', {'query': 'private'}), {
          'status': 'ok',
          'matches': [],
        });
      },
    );

    test(
      'serializes revisions and keeps retry receipts and tombstones body-free',
      () async {
        final host = store.session(sessions, work, session);
        final operation = newId();
        final first = await call(host, 'remember', {
          'text': 'original fact',
        }, operation: operation);
        final id = first['id'] as String;
        final ref = {'id': id, 'revision': 1};
        final child = await call(host, 'derive', {
          ...ref,
          'text': 'derived fact',
        });
        final opened = store.session(sessions, work, session);
        final results = await Future.wait([
          for (final value in ['updated one', 'updated two'])
            call(opened, 'correct', {...ref, 'text': value}).then<Object>(
              (result) => result,
              onError: (Object error) => error,
            ),
        ]);
        expect(results.whereType<Json>(), hasLength(1));
        expect(
          results.whereType<ToolFailure>().single.reason,
          'memoryRevisionConflict',
        );
        await expectLater(
          call(opened, 'replay', ref),
          failure('memoryNotFound'),
        );
        await expectLater(
          call(opened, 'replay', {'id': child['id'], 'revision': 1}),
          failure('memoryNotFound'),
        );
        expect(
          await call(opened, 'remember', {
            'text': 'original fact',
          }, operation: operation),
          {...first, 'duplicate': true},
        );
        await expectLater(
          call(opened, 'remember', {
            'text': 'changed request',
          }, operation: operation),
          failure('memoryOperationConflict'),
        );
        final maintenance = opened.maintenance();
        await Future.wait([
          maintenance.compact(),
          call(opened, 'forget', {'id': id, 'revision': 2}),
        ]);
        await opened.maintenance().compact();
        final disk = store.directory
            .listSync(recursive: true)
            .whereType<File>()
            .single;
        expect(
          disk.readAsStringSync(),
          isNot(
            contains(
              RegExp('original fact|derived fact|updated one|updated two'),
            ),
          ),
        );
        await expectLater(
          call(store.session(sessions, work, session), 'replay', {
            'id': id,
            'revision': 2,
          }),
          failure('memoryNotFound'),
        );
      },
    );

    test(
      'cleans interrupted staging and rejects unsafe storage locations',
      () async {
        final host = store.session(sessions, work, session);
        final first = await call(host, 'remember', {'text': 'committed fact'});
        final partition = store.directory
            .listSync()
            .whereType<Directory>()
            .single;
        final pending = File(p.join(partition.path, 'pending.json'))
          ..writeAsStringSync('uncommitted content');
        await host.maintenance().compact();
        expect(pending.existsSync(), isFalse);
        expect(
          (await call(host, 'replay', {
            'id': first['id'],
            'revision': 1,
          }))['record']['text'],
          'committed fact',
        );
        final badRoot = Directory(p.join(work.path, 'memory'));
        await expectLater(
          call(
            MemoryStore(badRoot).session(sessions, work, session),
            'recall',
            {'query': 'fact'},
          ),
          failure('invalidMemoryLocation'),
        );
        expect(badRoot.existsSync(), isFalse);
        final linked = Link(p.join(root.path, 'linked-memory'))
          ..createSync(store.directory.path);
        await expectLater(
          call(
            MemoryStore(
              Directory(linked.path),
            ).session(sessions, work, session),
            'recall',
            {'query': 'fact'},
          ),
          failure('invalidMemoryLocation'),
        );
      },
    );

    test(
      'graph workers isolate private memory and import only admitted artifacts',
      () async {
        final roles = GraphPolicy(
          {
            'producer': GraphRole(
              revision: 'producer-1',
              inputs: {},
              outputs: {
                'out': GraphPort('note', {'reader'}),
              },
              units: 1,
            ),
            'reader': GraphRole(
              revision: 'reader-1',
              inputs: {'in': 'note'},
              outputs: {
                'out': GraphPort('note', {'aggregate'}),
              },
              units: 1,
            ),
          },
          maxBudget: 5,
          maxParallel: 3,
        );
        final manifest = File(p.join(root.path, 'graph.json'))
          ..writeAsStringSync(
            jsonEncode({
              'version': 1,
              'budget': 4,
              'parallel': 2,
              'snapshot': <String, String>{},
              'tasks': [
                {'id': 'left', 'role': 'producer', 'inputs': {}},
                {'id': 'right', 'role': 'producer', 'inputs': {}},
                {
                  'id': 'reader',
                  'role': 'reader',
                  'inputs': {'in': 'left.out'},
                },
              ],
              'aggregate': ['reader.out'],
            }),
          );
        final leftRecord = Completer<Json>();
        final rightRecord = Completer<Json>();
        late MemoryHost finishedReader;
        final importOperation = newId();
        MemoryMaintenance? background;
        final workers = <String, GraphWorker>{
          'producer': (worker) async {
            final host = worker.memory!;
            final ours = worker.task == 'left' ? leftRecord : rightRecord;
            final theirs = worker.task == 'left' ? rightRecord : leftRecord;
            ours.complete(
              await call(host, 'remember', {'text': 'private ${worker.task}'}),
            );
            final foreign = await theirs.future;
            await expectLater(
              call(host, 'replay', {'id': foreign['id'], 'revision': 1}),
              failure('memoryNotFound'),
            );
            expect(
              (await call(host, 'recall', {'query': 'private'}))['matches'],
              hasLength(1),
            );
            return {'out': 'published ${worker.task}'};
          },
          'reader': (worker) async {
            final host = finishedReader = worker.memory!;
            final foreign = await leftRecord.future;
            await expectLater(
              call(host, 'replay', {'id': foreign['id'], 'revision': 1}),
              failure('memoryNotFound'),
            );
            await expectLater(
              call(host, 'import', {'alias': 'right'}),
              failure('memoryArtifactNotAdmitted'),
            );
            final local = await call(host, 'import', {
              'alias': 'in',
            }, operation: importOperation);
            if (worker.attempt == 1) {
              background = host.maintenance();
              throw const GraphPause();
            }
            expect(local['duplicate'], isTrue);
            await background!.compact();
            final read = await call(host, 'replay', {
              'id': local['id'],
              'revision': 1,
            });
            expect(read['record']['text'], 'published left');
            expect(read['record']['provenance']['artifact']['task'], 'left');
            expect(read['record']['provenance']['roleRevision'], 'reader-1');
            return {'out': 'accepted'};
          },
        };
        final graphRoot = Directory(p.join(root.path, 'graphs'));
        final graph = GraphStore(
          graphRoot,
          roles,
          workers,
          memory: GraphMemory(store, work, {'producer', 'reader'}),
        );
        expect((await graph.run('proof', manifest))['state'], 'incomplete');
        await expectLater(
          call(finishedReader, 'recall', {'query': 'published'}),
          failure('memoryDenied'),
        );
        final restored = GraphStore(
          graphRoot,
          roles,
          workers,
          memory: GraphMemory(store, work, {'producer', 'reader'}),
        );
        expect((await restored.resume('proof'))['state'], 'completed');
        await expectLater(
          GraphStore(graphRoot, roles, workers).resume('proof'),
          throwsFormatException,
        );
        final body = graphRoot
            .listSync(recursive: true)
            .whereType<File>()
            .where((file) => file.path.endsWith('events.jsonl'))
            .map((file) => file.readAsStringSync())
            .join();
        expect(body, isNot(contains('private left')));
        expect(body, isNot(contains('private right')));
      },
    );
  }, skip: !(Platform.isMacOS || Platform.isLinux));
}
