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
        var recovering = false;
        GeminiClient client(String model) => GeminiClient(
          model,
          '',
          (_, _, body, _, _) async* {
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
        }) => session.submit(
          newId(),
          resume ? '' : (nested ? 'start nested' : 'delegate'),
          null,
          (_) async => true,
          client: client('parent'),
          resume: resume,
          outputReserve: 128,
          taskEnvironment: (_, _, _) => environment(model),
        );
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
        Future<void> resume(String? model) async {
          var result = await submit(session, model);
          while (result.status == 'paused') {
            await drain(worker, (await session.read()).pause!['taskWait']);
            result = await submit(session, model);
          }
          expect(result.status, 'completed');
        }

        final pause = (await session.read()).pause!;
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
            await resume(changed);
          } on ToolFailure catch (error) {
            refusal = error;
          }
          expect(
            recoveryRequests,
            isEmpty,
            reason: 'A rejected resume must send no request.',
          );
          expect(refusal?.reason, 'taskRoleChanged');
          expect((await session.read()).pause!['sequence'], pause['sequence']);
        }
        await resume('A');
        expect(recoveryRequests, ['inspect:A']);
        expect(recoveryReceipts, [firstId]);
      },
    );
  }
}
