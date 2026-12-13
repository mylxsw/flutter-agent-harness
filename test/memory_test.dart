import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/graph.dart';
import 'package:flutter_agent_harness/rules.dart' show Rules;
import '../example/portable.dart' show ExampleDocuments;
import 'package:flutter_agent_harness/graph_io.dart';
import 'package:flutter_agent_harness/memory.dart';
import 'package:flutter_agent_harness/policy_host.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:flutter_agent_harness/src/graph_files.dart';
import 'package:flutter_agent_harness/workspace.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

Matcher failure(String code) =>
    throwsA(isA<ToolFailure>().having((e) => e.reason, 'reason', code));

class _GraphRecallPolicy extends HarnessPolicy {
  final bool Function() denyRecall;

  _GraphRecallPolicy(HarnessPolicy base, this.denyRecall)
    : super(
        base.options,
        base.workspace,
        base.commands,
        base.rules,
        base.tools,
        base.grants,
        base.record,
      );

  @override
  Json decision(String name, Tool tool, Json args) {
    final bound = super.decision(name, tool, args);
    return name == 'memory_recall' && denyRecall()
        ? {...bound, 'verdict': 'deny'}
        : bound;
  }
}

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
    store = MemoryStore(Directory(p.join(work.path, 'memory')));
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
    policy: policy ?? base(host.role),
    operation: operation ?? newId(),
    approve: approve ?? (_) async => true,
  );

  MemoryMaintenance maintenance(MemoryHost host, [HarnessPolicy? policy]) =>
      host.maintenance(policy: policy ?? base(host.role));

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
        expect(() => maintenance(reader), failure('memoryDenied'));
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
              gate.permissionMode = 'bypassPermissions';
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
        final background = maintenance(opened);
        await Future.wait([
          background.compact(),
          call(opened, 'forget', {'id': id, 'revision': 2}),
        ]);
        await maintenance(opened).compact();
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
        await maintenance(host).compact();
        expect(pending.existsSync(), isFalse);
        expect(
          (await call(host, 'replay', {
            'id': first['id'],
            'revision': 1,
          }))['record']['text'],
          'committed fact',
        );
        await expectLater(
          call(MemoryStore(work).session(sessions, work, session), 'recall', {
            'query': 'fact',
          }),
          failure('invalidMemoryLocation'),
        );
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
      'hosted rule revocation while file memory waits for its lock',
      () async {
        final host = store.session(sessions, work, session);
        await call(host, 'remember', {'text': 'blue'});
        final rules = Rules(ExampleDocuments(), host.workspace);
        final gate = HarnessPolicy.hosted(
          PolicyOptions(storedRules: rules),
          host.workspace,
        );
        final dir = store.directory.listSync().whereType<Directory>().single;
        final lock = lockGraphDirectory(dir.path)!;
        late Future<void> rejected;
        try {
          rejected = expectLater(
            host.maintenance(policy: gate).compact(),
            failure('memoryDenied'),
          );
          await Future<void>.delayed(Duration.zero);
          await rules.add({
            'effect': 'deny',
            'scope': {'kind': 'any'},
          }, newId());
        } finally {
          closeGraphLock(lock);
        }
        await rejected;
      },
    );

    test(
      'maintenance rechecks a live deny before touching the snapshot',
      () async {
        final host = store.session(sessions, work, session);
        await call(host, 'remember', {'text': 'live content'});
        final partition = store.directory
            .listSync()
            .whereType<Directory>()
            .single;
        final pending = File(p.join(partition.path, 'pending.json'))
          ..writeAsStringSync('interrupted staging');
        final gate = base('coding');
        final job = maintenance(host, gate);
        final lock = lockGraphDirectory(partition.path)!;
        late Future<void> rejected;
        try {
          rejected = expectLater(job.compact(), failure('memoryDenied'));
          // Let the job pass its entry check and wait for the held lock.
          await Future<void>.delayed(Duration.zero);
          gate.rules!.add({
            'effect': 'deny',
            'scope': {'kind': 'any'},
          }, newId());
          expect(() => maintenance(host, gate), failure('memoryDenied'));
        } finally {
          closeGraphLock(lock);
        }
        await rejected;
        expect(pending.readAsStringSync(), 'interrupted staging');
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
        late WorkerMemory finishedReader;
        final importOperation = newId();
        final editOperation = newId();
        var denyImport = true;
        var denyRecall = false;
        var recallChecks = 0;
        late String importedId;
        late Json source;
        final workers = <String, GraphWorker>{
          'producer': (worker) async {
            final host = worker.memory!;
            final ours = worker.task == 'left' ? leftRecord : rightRecord;
            final theirs = worker.task == 'left' ? rightRecord : leftRecord;
            await expectLater(
              host.invoke('memory_remember', {'text': 'deny this'}),
              failure('memoryDenied'),
            );
            ours.complete(
              await host.invoke('memory_remember', {
                'text': 'private ${worker.task}',
              }),
            );
            final foreign = await theirs.future;
            await expectLater(
              host.invoke('memory_replay', {
                'id': foreign['id'],
                'revision': 1,
              }),
              failure('memoryNotFound'),
            );
            expect(
              (await host.invoke('memory_recall', {
                'query': 'private',
              }))['matches'],
              hasLength(1),
            );
            return {'out': 'published ${worker.task}'};
          },
          'reader': (worker) async {
            final host = finishedReader = worker.memory!;
            final foreign = await leftRecord.future;
            await expectLater(
              host.invoke('memory_replay', {
                'id': foreign['id'],
                'revision': 1,
              }),
              failure('memoryNotFound'),
            );
            await expectLater(
              host.invoke('memory_import', {'alias': 'right'}),
              failure('memoryArtifactNotAdmitted'),
            );
            if (worker.attempt == 1) {
              await expectLater(
                host.invoke('memory_import', {'alias': 'in'}),
                failure('memoryDenied'),
              );
              expect(
                (await host.invoke('memory_recall', {
                  'query': 'published',
                }))['matches'],
                isEmpty,
              );
              final local = await host.invoke('memory_import', {
                'alias': 'in',
              }, operation: importOperation);
              importedId = local['id'] as String;
              source =
                  (await host.invoke('memory_replay', {
                        'id': importedId,
                        'revision': 1,
                      }))['record']['provenance']
                      as Json;
              final partition = store.directory
                  .listSync()
                  .whereType<Directory>()
                  .singleWhere(
                    (dir) => File(
                      p.join(dir.path, 'snapshot.json'),
                    ).readAsStringSync().contains(importedId),
                  );
              final lock = lockGraphDirectory(partition.path)!;
              recallChecks = 0;
              late Future<void> rejected;
              try {
                rejected = expectLater(
                  host.invoke('memory_recall', {'query': 'published'}),
                  failure('memoryDenied'),
                );
                await Future<void>.delayed(Duration.zero);
                expect(recallChecks, 2);
                denyRecall = true;
              } finally {
                closeGraphLock(lock);
              }
              await rejected;
              expect(recallChecks, 3);
              await expectLater(
                host.invoke('memory_recall', {'query': 'published'}),
                failure('memoryDenied'),
              );
              denyRecall = false;
              expect(source['artifact']['task'], 'left');
              await host.invoke('memory_correct', {
                'id': importedId,
                'revision': 1,
                'text': 'corrected private copy',
              }, operation: editOperation);
              final disk = store.directory
                  .listSync(recursive: true)
                  .whereType<File>()
                  .map((file) => file.readAsStringSync())
                  .join();
              expect(disk, isNot(contains('published left')));
              throw const GraphPause();
            }
            final read = (await host.invoke('memory_replay', {
              'id': importedId,
              'revision': 2,
            }))['record'];
            expect(read['text'], 'corrected private copy');
            expect(read['provenance']['artifact'], source['artifact']);
            expect(read['provenance']['source'], source);
            expect(read['provenance']['operation'], editOperation);
            await host.invoke('memory_forget', {
              'id': importedId,
              'revision': 2,
            });
            await expectLater(
              host.invoke('memory_replay', {'id': importedId, 'revision': 2}),
              failure('memoryNotFound'),
            );
            return {'out': 'accepted'};
          },
        };
        GraphMemory graphMemory() => GraphMemory(
          store,
          work,
          {'producer', 'reader'},
          policyFor: (role, session) => _GraphRecallPolicy(base(role), () {
            recallChecks++;
            return denyRecall;
          }),
          approve: (_, approval) async {
            if (approval.arguments['text'] == 'deny this') return false;
            if (approval.metadata['name'] == 'memory_import' && denyImport) {
              denyImport = false;
              return false;
            }
            return true;
          },
        );
        final graphRoot = Directory(p.join(root.path, 'graphs'));
        final graph = GraphStore(
          graphRoot,
          roles,
          workers,
          memory: graphMemory(),
        );
        expect((await graph.run('proof', manifest))['state'], 'incomplete');
        await expectLater(
          finishedReader.invoke('memory_recall', {'query': 'published'}),
          failure('memoryDenied'),
        );
        final restored = GraphStore(
          graphRoot,
          roles,
          workers,
          memory: graphMemory(),
        );
        expect((await restored.resume('proof'))['state'], 'completed');
        await expectLater(
          GraphStore(graphRoot, roles, workers).resume('proof'),
          throwsFormatException,
        );
        final snapshots = store.directory
            .listSync(recursive: true)
            .whereType<File>()
            .map((file) => file.readAsStringSync())
            .join();
        expect(snapshots, isNot(contains('corrected private copy')));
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
