import 'package:flutter_agent_harness/harness.dart';
import 'package:flutter_agent_harness/providers/gemini.dart';
import 'package:test/test.dart';

import '../example/portable.dart' show ExampleStore;

const outerArgs = {
  'target': 'subagent:reviewer',
  'title': 'Outer',
  'prompt': 'delegate',
  'workspaceMode': 'inherit_readonly',
};

const zeroPrices = {
  'currency': 'USD',
  'inputPerMillion': 0,
  'outputPerMillion': 0,
};

final class _AskBeforeDispatch implements PolicyGate {
  @override
  String get role => 'host';

  @override
  Json decision(String name, Tool tool, Json args) => {
    'verdict': name == 'task_dispatch' ? 'ask' : 'allow',
    'permissionMode': 'default',
    'fingerprint': 'fixture-policy',
    'deciding': {'code': 'fixture'},
  };

  @override
  List<String> offers(Json decision) => ['once'];

  @override
  Json persist(String answer, String name, Json decision, Json call) => {};

  @override
  Json snapshot() => {};

  @override
  Future<void> beforeExecution(Json call) async {}
}

void main() {
  for (final nested in [false, true]) {
    test(
      'pending role dispatch survives restart and drift (nested=$nested)',
      () async {
        final taskStore = ExampleStore();
        final sessionStore = ExampleStore();
        final sessions = Sessions(sessionStore);
        final owner = await sessions.create();
        final repository = sessions.session(owner);
        final initialRequests = <String>[], recoveryRequests = <String>[];
        final initialReceipts = <String>[], recoveryReceipts = <String>[];
        final extensionRequests = <String>[];
        var recovering = false;
        var recoveryTraffic = 0;
        final initialDeadline = DateTime.now().toUtc().add(
          const Duration(hours: 1),
        );
        final extendedDeadline = initialDeadline.add(const Duration(hours: 1));
        GeminiClient client(String model) => GeminiClient(
          model,
          '',
          (_, _, body, _, _) async* {
            if (recovering) recoveryTraffic++;
            final contents = body['contents'] as List;
            final prompt = contents.first['parts'].first['text'];
            final parts = [
              if (prompt == 'start nested' && contents.length == 1)
                {
                  'functionCall': {
                    'name': 'task_dispatch',
                    'args': {...outerArgs, 'wait': true},
                  },
                }
              else if (prompt == 'delegate' && contents.length == 1)
                for (final (target, message) in [
                  ('subagent:reviewer', 'read'),
                  ('subagent:audit', 'inspect'),
                ])
                  {
                    'functionCall': {
                      'name': 'task_dispatch',
                      'args': {
                        ...outerArgs,
                        'target': target,
                        'prompt': message,
                        'wait': true,
                      },
                    },
                  }
              else
                {'text': 'done'},
            ];
            if (prompt == 'read' || prompt == 'inspect') {
              (recovering ? recoveryRequests : initialRequests).add(
                '$prompt:$model',
              );
            }
            if (prompt == 'delegate' && contents.length > 1) {
              final response =
                  contents[2]['parts'].first['functionResponse']['response']
                      as Json;
              (recovering ? recoveryReceipts : initialReceipts).add(
                response['taskId'] as String,
              );
            }
            yield {
              'candidates': [
                {
                  'content': {'parts': parts},
                  'finishReason': 'STOP',
                },
              ],
            };
          },
          false,
          128,
        );
        TaskEnvironment environment(String? model) => TaskEnvironment(
          model: () => client('parent'),
          permissionMode: 'default',
          tools: taskToolNames,
          outputReserve: 128,
          roles: [
            if (model != null)
              TaskRole(
                name: 'audit',
                model: model,
                instructions: 'Inspect the fixture.',
                prices: zeroPrices,
                createClient: (model, brief, _) =>
                    client(model)..instructions = brief,
              ),
          ],
        );
        Future<HarnessEngine> open() =>
            HarnessEngine.stored(taskStore, namespace: 'role-checkpoint');
        Future<TurnOutcome> submit(
          DurableSession session,
          String? model, {
          bool resume = true,
          bool extend = false,
        }) async {
          var environments = 0;
          final request = newId();
          if (extend) extensionRequests.add(request);
          try {
            return await session.submit(
              request,
              resume ? '' : (nested ? 'start nested' : 'delegate'),
              null,
              (_) async => true,
              client: client('parent'),
              resume: resume,
              costLimit: 100,
              tokenBudget: 100000,
              prices: zeroPrices,
              deadline: resume
                  ? (extend ? extendedDeadline : null)
                  : initialDeadline,
              addCost: extend ? 17 : null,
              addTokens: extend ? 23 : null,
              outputReserve: 128,
              taskEnvironment: (_, _, deadline) {
                environments++;
                if (extend) expect(deadline, extendedDeadline);
                return environment(model);
              },
            );
          } finally {
            expect(environments, 1);
          }
        }

        Future<void> drain(Orchestrator runtime, Json spec) => runtime
            .wait(owner, spec, Cancellation())
            .timeout(const Duration(seconds: 5));
        final initial = await open();
        addTearDown(initial.close);
        final runtime = initial.orchestrator!;
        final initialSession = DurableSession.stored(
          repository,
          engine: initial,
        );
        addTearDown(initialSession.close);
        expect(
          (await submit(initialSession, 'A', resume: false)).status,
          'paused',
        );
        final wait = (await initialSession.read()).pause!['taskWait'] as Json;
        final waitingTask = (wait['taskIds'] as List).single as String;
        await drain(runtime, wait);
        expect(runtime.statusFor(owner, waitingTask)['state'], 'succeeded');
        await initialSession.close();
        await initial.close();
        final firstId = nested ? initialReceipts.single : waitingTask;
        if (nested) {
          final key = taskStore.data.keys.single;
          final saved = taskStore.data[key]!;
          final cut = saved.rows.indexWhere(
            (row) =>
                row['childTask'] == waitingTask && row['type'] == 'runResumed',
          );
          expect(cut, isPositive);
          final retained = saved.rows.take(cut).toList();
          final admittedChildren = retained
              .where(
                (row) =>
                    row['state'] == 'queued' &&
                    row['task']?['parentTaskId'] == waitingTask,
              )
              .map((row) => row['task']['taskId']);
          expect(admittedChildren, [firstId]);
          expect(
            retained.lastWhere(
              (row) => row['task']?['taskId'] == firstId,
            )['state'],
            'succeeded',
          );
          taskStore.data[key] = JournalData(retained, blobs: saved.blobs);
        }
        expect(initialRequests, ['read:parent', if (nested) 'inspect:A']);
        recovering = true;
        final restored = await open();
        addTearDown(restored.close);
        final worker = restored.orchestrator!;
        expect(worker.statusFor(owner, firstId)['output'], 'done');
        final session = DurableSession.stored(repository, engine: restored);
        addTearDown(session.close);
        Future<void> resume(String? model, {bool extend = false}) async {
          var result = await submit(session, model, extend: extend);
          while (result.status == 'paused') {
            await drain(worker, (await session.read()).pause!['taskWait']);
            result = await submit(session, model);
          }
          expect(result.status, 'completed');
        }

        final pause = (await session.read()).pause!;
        final originalHistory = await repository.history();
        if (!nested) {
          final key = sessionStore.data.keys.single;
          final saved = sessionStore.data[key]!;
          final checkpoint = pause['checkpoint'] as Json;
          final pending = (checkpoint['next']['calls'] as List).last as Json;
          final bindings = checkpoint['taskRoleBindings'] as Json;
          expect(bindings.keys, [pending['toolCallId']]);
          expect(bindings.values.single, matches(r'^[a-f0-9]{64}$'));
          sessionStore.data[key] = JournalData([
            for (final row in saved.rows)
              if (row['sequence'] == pause['sequence'])
                {
                  ...row,
                  'checkpoint': {...checkpoint}..remove('taskRoleBindings'),
                }
              else
                row,
          ], blobs: saved.blobs);
          await expectLater(
            resume('A'),
            throwsA(
              isA<ToolFailure>().having(
                (e) => e.reason,
                'reason',
                'taskRoleBindingMissing',
              ),
            ),
          );
          expect(recoveryRequests, isEmpty);
          sessionStore.data[key] = saved;
        }
        for (final changed in ['B', null]) {
          ToolFailure? refusal;
          try {
            await resume(changed, extend: true);
          } on ToolFailure catch (error) {
            refusal = error;
          }
          expect(
            recoveryRequests,
            isEmpty,
            reason: 'A rejected resume must send no request.',
          );
          expect(refusal?.reason, 'taskRoleChanged');
          expect(recoveryTraffic, 0);
          expect(
            await repository.history(),
            originalHistory,
            reason:
                'A rejected resume must preserve budget, deadline and checkpoint.',
          );
          expect((await session.read()).pause!['sequence'], pause['sequence']);
        }
        await resume('A', extend: true);
        final extensions = (await repository.history())
            .where((row) => row['type'] == 'budgetExtended')
            .toList();
        expect(extensions, hasLength(2));
        expect(
          extensions.singleWhere(
            (row) => row.containsKey('deadline'),
          )['deadline'],
          extendedDeadline.toIso8601String(),
        );
        final topUp = extensions.singleWhere(
          (row) => row.containsKey('costMicros'),
        );
        expect(topUp['costMicros'], 17);
        expect(topUp['tokens'], 23);
        expect(extensionRequests.toSet(), hasLength(3));
        expect(extensions.map((row) => row['requestId']).toSet(), {
          extensionRequests.last,
        });
        expect(recoveryRequests, ['inspect:A']);
        expect(recoveryReceipts, [firstId]);
      },
    );
  }

  test(
    'an interrupted named dispatch must be approved again under the original role',
    () async {
      final taskStore = ExampleStore();
      final sessions = Sessions(ExampleStore());
      final owner = await sessions.create();
      final repository = sessions.session(owner);
      final requests = <String>[];
      var approvals = 0;
      var parentRequests = 0;
      Future<HarnessEngine> open() =>
          HarnessEngine.stored(taskStore, namespace: 'approval-role');
      Future<TurnOutcome> submit(
        DurableSession session,
        String? role, {
        bool resume = true,
      }) => session.submit(
        newId(),
        resume ? '' : 'Request approval',
        (history, _) async {
          parentRequests++;
          return history.last['role'] == 'tool'
              ? Reply.answer('done')
              : Reply.call('task_dispatch', {
                  ...outerArgs,
                  'target': 'subagent:audit',
                  'prompt': 'inspect',
                  'taskRoleBinding': 'untrusted-binding',
                });
        },
        (_) async {
          approvals++;
          if (!resume)
            throw HostFailure(
              'fixture interruption',
              StateError('Host disconnected'),
            );
          expect(requests, isEmpty);
          return true;
        },
        resume: resume,
        hostPolicy: _AskBeforeDispatch(),
        taskEnvironment: (_, _, _) => TaskEnvironment(
          model: () => throw StateError('Expected a named role'),
          permissionMode: 'default',
          tools: taskToolNames,
          roles: [
            if (role != null)
              TaskRole(
                name: 'audit',
                model: role,
                instructions: 'Inspect the fixture.',
                createClient: (model, brief, _) => GeminiClient(
                  model,
                  '',
                  (_, _, _, _, _) async* {
                    requests.add(model);
                    yield {
                      'candidates': [
                        {
                          'content': {
                            'parts': [
                              {'text': 'done'},
                            ],
                          },
                          'finishReason': 'STOP',
                        },
                      ],
                    };
                  },
                  false,
                  128,
                )..instructions = brief,
              ),
          ],
        ),
      );
      final initial = await open();
      addTearDown(initial.close);
      final first = DurableSession.stored(repository, engine: initial);
      addTearDown(first.close);
      await expectLater(
        submit(first, 'A', resume: false),
        throwsA(isA<HostFailure>()),
      );
      final before = await repository.history();
      final approval = before.singleWhere(
        (row) => row['type'] == 'approvalRequested',
      );
      expect(approval['taskRoleBinding'], matches(r'^[a-f0-9]{64}$'));
      expect(before.where((row) => row['type'] == 'approvalDecided'), isEmpty);
      expect(requests, isEmpty);
      await first.close();
      await initial.close();

      final restored = await open();
      addTearDown(restored.close);
      final session = DurableSession.stored(repository, engine: restored);
      addTearDown(session.close);
      Future<String> resume(String? role) async {
        try {
          return (await submit(session, role)).status;
        } on ToolFailure catch (error) {
          return error.reason;
        }
      }

      final refused = [await resume('B'), await resume(null)];
      final pause = (await session.read()).pause!;
      expect(pause['reason'], 'awaitingApproval');
      expect(pause['checkpoint']['taskRoleBindings'], {
        approval['toolCallId']: approval['taskRoleBinding'],
      });
      expect(requests, isEmpty);
      expect(parentRequests, 1);
      expect(approvals, 1);
      expect(
        await resume('A'),
        'completed',
        reason: 'The original role must be able to ask again.',
      );
      expect(refused, ['taskRoleChanged', 'taskRoleChanged']);
      final runtime = restored.orchestrator!;
      final admitted = runtime.listSession(owner).single;
      await runtime.wait(owner, {
        'taskIds': [admitted['taskId']],
      }, Cancellation());
      expect(
        runtime.statusFor(owner, admitted['taskId'])['state'],
        'succeeded',
      );
      final after = await repository.history();
      final approvalsRequested = after.where(
        (row) => row['type'] == 'approvalRequested',
      );
      expect(approvalsRequested, hasLength(2));
      expect(
        approvalsRequested.map((row) => row['toolCallId']).toSet(),
        hasLength(1),
      );
      expect(
        after.where((row) => row['type'] == 'approvalDecided'),
        hasLength(1),
      );
      expect(approvals, 2);
      expect(requests, ['A']);
    },
  );
}
