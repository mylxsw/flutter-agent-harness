import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/harness.dart';
import 'package:flutter_agent_harness/policy_host.dart' show digest;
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

final class _FixtureModel implements ModelClient {
  _FixtureModel(this.reply, {this.onTools});
  final FutureOr<Json> Function(List<Json> history) reply;
  final void Function(Set<String>)? onTools;

  @override
  String get adapter => 'fixture';

  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    onTools?.call(schemas.keys.toSet());
    final result = await reply(history);
    if (result['name'] case final String tool) {
      yield CallFragment(
        0,
        jsonEncode(result['arguments']),
        name: tool,
        id: newId(),
      );
      yield AttemptCompleted('toolUse', 'tool_calls');
    } else {
      yield TextDelta(result['answer'] as String);
      yield AttemptCompleted('endTurn', 'stop');
    }
  }
}

final class _AskBeforeTool implements PolicyGate {
  _AskBeforeTool([this.toolName = 'task_dispatch', this.verdict = 'ask']);
  final String toolName, verdict;

  @override
  String get role => 'host';

  @override
  Json decision(String name, Tool tool, Json args) => {
    'verdict': name == toolName ? verdict : 'allow',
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
  test('legacy pending role bindings require an inherited tool set', () {
    TaskEnvironment environment({List<String>? tools}) => TaskEnvironment(
      model: () => throw StateError('No model expected'),
      permissionMode: 'default',
      tools: {'task_list'},
      roles: [
        TaskRole(
          name: 'audit',
          model: 'fixture',
          instructions: 'Check.',
          tools: tools,
          createClient: (_, _, _) => throw StateError('No model expected'),
        ),
      ],
    );
    final checkpoint = {
      'taskRoleBindings': {
        'pending': digest({
          'target': 'subagent:audit',
          'role': digest({
            'target': 'subagent:audit',
            'model': 'fixture',
            'revision': null,
            'instructions': 'Check.',
            'thinkingLevel': null,
            'prices': null,
            'outputReserve': 8192,
          }),
        }),
      },
    };
    final calls = [
      {
        'name': 'task_dispatch',
        'toolCallId': 'pending',
        'arguments': {...outerArgs, 'target': 'subagent:audit'},
      },
    ];
    Orchestrator.verifyCheckpointRoles(checkpoint, calls, null, environment());
    expect(
      () => Orchestrator.verifyCheckpointRoles(
        checkpoint,
        calls,
        null,
        environment(tools: []),
      ),
      throwsA(
        isA<ToolFailure>().having((e) => e.reason, 'reason', 'taskRoleChanged'),
      ),
    );
  });

  test(
    'named read allowlist still requires approval and confines paths',
    () async {
      final root = Directory.systemTemp.createTempSync('role-tools-');
      addTearDown(() => root.deleteSync(recursive: true));
      final workspace = Directory('${root.path}/work')..createSync();
      File('${workspace.path}/note').writeAsStringSync('in scope');
      File('${root.path}/outside').writeAsStringSync('outside');
      if (!Platform.isWindows) {
        Link('${workspace.path}/link').createSync('${root.path}/outside');
      }
      final store = ExampleStore();
      final runtime = await Orchestrator.open(
        store,
        namespace: 'role-tools',
        approvals: ApprovalCoordinator(),
      );
      addTearDown(runtime.close);
      final effects = <Json>[];
      final approved = Completer<void>();
      var approvals = 0;
      final paths = ['note', '../outside', if (!Platform.isWindows) 'link'];
      const unavailableInChild = {
        'run_command',
        'skill_activate',
        'mcp__fixture__read',
        'host_fixture',
        'search_text',
        'glob_files',
        'write_file',
      };
      final requested = ['read_file', 'list_dir', ...unavailableInChild];
      TaskRole registration(List<String> names) => TaskRole(
        name: 'audit',
        model: 'fixture',
        instructions: 'Read the fixture.',
        tools: names,
        createClient: (_, _, _) => _FixtureModel((history) {
          if (history.last['role'] == 'tool')
            effects.add(history.last['result'] as Json);
          if (effects.length == paths.length + 1) return {'answer': 'checked'};
          return effects.length == paths.length
              ? {'name': 'list_dir', 'arguments': <String, dynamic>{}}
              : {
                  'name': 'read_file',
                  'arguments': {'path': paths[effects.length]},
                };
        }, onTools: (tools) => expect(tools, {'read_file'})),
      );
      expect(() => registration(['read_*']), throwsFormatException);
      final audit = registration(requested);
      requested.add('task_dispatch');
      expect(audit.tools, {'read_file', 'list_dir', ...unavailableInChild});
      final owner = newId();
      final task = await runtime.dispatchAsync(
        TaskScope(
          sessionId: owner,
          runId: newId(),
          budget: TreeBudget(),
          environment: TaskEnvironment(
            workspace: workspace.path,
            model: () => throw StateError('Expected a named role'),
            permissionMode: 'default',
            tools: {'read_file', 'task_dispatch', ...unavailableInChild},
            roles: [audit],
            policy: _AskBeforeTool('read_file'),
            event: (row) {
              if (row['type'] == 'approvalDecided') approved.complete();
            },
            approve: (_) async {
              approvals++;
              return const ApprovalDecision('once');
            },
          ),
        ),
        TaskRequest({
          ...outerArgs,
          'target': 'subagent:audit',
        }, defaultKey: 'read'),
      );
      await approved.future.timeout(const Duration(seconds: 5));
      await runtime.wait(owner, {
        'taskIds': [task.id],
      }, Cancellation());
      expect(runtime.statusFor(owner, task.id)['output'], 'checked');
      expect(approvals, 1);
      expect(effects.first['content'], 'in scope');
      final denied = effects.skip(1).take(paths.length - 1).toList();
      expect(denied.first['reason'], contains('workspace-relative path'));
      if (!Platform.isWindows) {
        expect(
          denied.last['reason'],
          contains('Symbolic links are unavailable'),
        );
      }
      expect(effects.last, {'status': 'unavailable'});
      expect(
        store.data.values.single.rows
            .where((row) => row['type'] == 'toolStarted')
            .map((row) => row['name']),
        ['read_file'],
      );
    },
  );

  for (final (scenario, nextModel) in [
    ('changed', 'B'),
    ('removed', null),
    ('revoked tool', 'A'),
    ('stricter parent', 'A'),
    ('terminal receipt', null),
    ('disabled task tools terminal receipt', null),
    ('durable terminal receipt', null),
  ]) {
    test('live dispatch resume with $scenario role', () async {
      final terminal = scenario.endsWith('terminal receipt');
      final durable = scenario == 'durable terminal receipt';
      final sessions = Sessions(ExampleStore());
      final owner = await sessions.create();
      final repository = sessions.session(owner);
      final taskStore = ExampleStore();
      Future<HarnessEngine> open() =>
          HarnessEngine.stored(taskStore, namespace: 'live-role');
      var engine = await open();
      var session = DurableSession.stored(repository, engine: engine);
      addTearDown(() async {
        await session.close();
        await engine.close();
      });
      final runtime = engine.orchestrator!;
      final parentResults = <Json>[];
      final childRequests = <String>[];
      final questionGate = Completer<void>();
      final questionClosed = Completer<void>();
      var parentRequests = 0, starts = 0;
      final originalDeadline = DateTime.now().toUtc().add(
        const Duration(hours: 1),
      );
      final extendedDeadline = originalDeadline.add(const Duration(hours: 1));
      final parent = _FixtureModel((history) {
        parentRequests++;
        if (history.last['role'] == 'tool') {
          parentResults.add(history.last['result'] as Json);
          return {'answer': 'continued'};
        }
        return {
          'name': 'task_dispatch',
          'arguments': {
            ...outerArgs,
            'target': 'subagent:audit',
            'wait': true,
            if (durable) 'openSession': true,
          },
        };
      });
      TaskEnvironment environment(
        String? role,
        Set<String>? roleTools,
        bool allowQuestion,
        String permissionMode,
        DateTime? deadline,
      ) => TaskEnvironment(
        model: () => throw StateError('Expected a named role'),
        permissionMode: permissionMode,
        tools: {...taskToolNames, if (allowQuestion) 'ask_user'},
        deadline: deadline,
        event: (row) {
          if (row['type'] == 'questionClosed') questionClosed.complete();
        },
        roles: [
          if (role != null)
            TaskRole(
              name: 'audit',
              model: role,
              instructions: 'Inspect the fixture.',
              prices: zeroPrices,
              outputReserve: 128,
              tools: roleTools ?? {'ask_user', 'task_list'},
              createClient: (model, _, _) {
                starts++;
                return _FixtureModel((history) async {
                  childRequests.add(model);
                  if (history.last['role'] == 'tool') {
                    return {'answer': 'answered'};
                  }
                  await questionGate.future;
                  return {
                    'name': 'ask_user',
                    'arguments': {
                      'question': 'Choose one',
                      'options': [
                        {'id': 'a', 'label': 'First'},
                      ],
                    },
                  };
                });
              },
            ),
        ],
      );
      Future<TurnOutcome> submit(
        String request,
        String? role, {
        bool resume = true,
        Set<String>? roleTools,
        bool allowQuestion = true,
        bool taskTools = true,
        bool denyDispatch = false,
        String permissionMode = 'default',
      }) => session.submit(
        request,
        resume ? '' : 'delegate',
        null,
        (_) async => true,
        client: parent,
        hostPolicy: denyDispatch
            ? _AskBeforeTool('task_dispatch', 'deny')
            : null,
        resume: resume,
        costLimit: 100,
        tokenBudget: 100000,
        prices: zeroPrices,
        outputReserve: 128,
        deadline: resume ? extendedDeadline : originalDeadline,
        addCost: resume ? 17 : null,
        addTokens: resume ? 23 : null,
        taskEnvironment: !taskTools
            ? null
            : (_, _, deadline) => environment(
                role,
                roleTools,
                allowQuestion,
                permissionMode,
                deadline,
              ),
      );
      final initial = await submit(
        'start',
        'A',
        resume: false,
      ).whenComplete(() => questionGate.complete());
      expect(initial.status, 'paused');
      final pause = (await session.read()).pause!;
      final wait = pause['taskWait'] as Json;
      final id = (wait['taskIds'] as List).single as String;
      await runtime
          .wait(owner, wait, Cancellation())
          .timeout(const Duration(seconds: 10));
      final child = runtime.statusFor(owner, id);
      expect(child['state'], 'waiting_input');
      expect((parentRequests, childRequests.length, starts), (1, 1, 1));

      Future<void> answer() async {
        runtime.message(owner, id, {
          'questionId': child['input']['questionId'],
          'answer': {'choice': 'a'},
        });
        await questionClosed.future.timeout(const Duration(seconds: 10));
        await runtime
            .wait(owner, {
              'taskIds': [id],
            }, Cancellation())
            .timeout(const Duration(seconds: 10));
        expect(runtime.statusFor(owner, id)['state'], 'succeeded');
      }

      if (terminal) {
        await answer();
        final original = runtime.statusFor(owner, id);
        await session.close();
        await engine.close();
        engine = await open();
        session = DurableSession.stored(repository, engine: engine);
        if (durable) {
          final before = await repository.history();
          for (final (request, role, enabled, mode, reason) in [
            (
              'disabled',
              'A',
              false,
              'default',
              'subagentSessionEnvironmentUnavailable',
            ),
            ('removed', null, true, 'default', 'taskRoleChanged'),
            ('weaker', 'A', true, 'plan', 'taskReadOnlyParent'),
            (
              'elevated',
              'A',
              true,
              'bypassPermissions',
              'subagentSessionBindingChanged',
            ),
          ]) {
            await expectLater(
              submit(request, role, taskTools: enabled, permissionMode: mode),
              throwsA(
                isA<ToolFailure>().having(
                  (error) => error.reason,
                  'reason',
                  reason,
                ),
              ),
            );
            expect(await repository.history(), before);
            expect((await session.read()).pause, pause);
            expect(engine.orchestrator!.statusFor(owner, id), original);
            expect((parentRequests, childRequests.length, starts), (1, 2, 1));
          }
          await expectLater(
            submit('denied', 'A', denyDispatch: true),
            throwsA(
              isA<ToolFailure>().having(
                (error) => error.reason,
                'reason',
                'taskResumePolicyDenied',
              ),
            ),
          );
          expect(await repository.history(), before);
          expect((parentRequests, childRequests.length, starts), (1, 2, 1));
        }
      } else {
        final before = await repository.history();
        String? refusal;
        try {
          await submit(
            'drift',
            nextModel,
            roleTools: scenario == 'revoked tool' ? {'task_list'} : null,
            allowQuestion: scenario != 'stricter parent',
          );
        } on ToolFailure catch (error) {
          refusal = error.reason;
        }
        final after = await repository.history();
        expect(
          (
            refusal,
            parentRequests,
            childRequests.length,
            (await session.read()).pause?['sequence'],
            after.where((row) => row['type'] == 'budgetExtended').length,
          ),
          ('taskRoleChanged', 1, 1, pause['sequence'], 0),
        );
        expect(after, before);
        expect(runtime.statusFor(owner, id), child);
      }
      expect(
        (await submit(
          'accepted',
          terminal && !durable ? nextModel : 'A',
          taskTools: scenario != 'disabled task tools terminal receipt',
          roleTools: {'task_list', 'ask_user'},
        )).status,
        'completed',
      );
      expect(parentResults.single['taskId'], id);
      expect(
        parentResults.single['state'],
        terminal ? 'succeeded' : 'waiting_input',
      );
      if (!terminal) await answer();
      expect(parentRequests, 2);
      expect(childRequests, ['A', 'A']);
      expect(starts, 1);
      expect(engine.orchestrator!.listSession(owner).single['taskId'], id);
      final extensions = (await repository.history())
          .where((row) => row['type'] == 'budgetExtended')
          .toList();
      expect(extensions, hasLength(2));
      expect(extensions.map((row) => row['requestId']).toSet(), {'accepted'});
      final credits = extensions.singleWhere(
        (row) => row.containsKey('costMicros'),
      );
      expect(credits['costMicros'], 17);
      expect(credits['tokens'], 23);
      expect(
        extensions.singleWhere(
          (row) => row.containsKey('deadline'),
        )['deadline'],
        extendedDeadline.toIso8601String(),
      );
    });
  }

  for (final (nested, linked) in [
    (false, false),
    (true, false),
    if (!Platform.isWindows) (true, true),
  ]) {
    test(
      'pending role dispatch survives restart and drift (nested=$nested, linked=$linked)',
      () async {
        Link? workspaceLink;
        Directory? workspace;
        if (linked) {
          final fixture = Directory.systemTemp.createTempSync('role-linked-');
          addTearDown(() => fixture.deleteSync(recursive: true));
          workspace = Directory('${fixture.path}/real')..createSync();
          File('${workspace.path}/note').writeAsStringSync('original');
          workspaceLink = Link('${fixture.path}/alias')
            ..createSync(workspace.path);
        }
        final taskStore = ExampleStore();
        final sessionStore = ExampleStore();
        final sessions = Sessions(sessionStore);
        final owner = await sessions.create();
        final repository = sessions.session(owner);
        final initialRequests = <String>[], recoveryRequests = <String>[];
        final initialReceipts = <Json>[], recoveryReceipts = <Json>[];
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
                for (final (target, message)
                    in linked
                        ? [('subagent:audit', 'bound')]
                        : [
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
                        if (linked) 'openSession': true,
                      },
                    },
                  }
              else if (prompt == 'bound' && contents.length == 1)
                {
                  'functionCall': {
                    'name': 'read_file',
                    'args': {'path': 'note'},
                  },
                }
              else
                {'text': 'done'},
            ];
            if (prompt == 'bound' && contents.length > 1) {
              final result =
                  contents[2]['parts'].first['functionResponse']['response']
                      as Json;
              expect(result['content'], 'original');
            }
            if (const {'read', 'inspect', 'bound'}.contains(prompt)) {
              (recovering ? recoveryRequests : initialRequests).add(
                '$prompt:$model',
              );
            }
            if (prompt == 'delegate' && contents.length > 1) {
              final response =
                  contents[2]['parts'].first['functionResponse']['response']
                      as Json;
              (recovering ? recoveryReceipts : initialReceipts).add(response);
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
        TaskEnvironment environment(String? model, {required bool revoked}) =>
            TaskEnvironment(
              workspace: workspaceLink?.path ?? '',
              model: () => client('parent'),
              permissionMode: 'default',
              tools: {...taskToolNames, if (linked) 'read_file'},
              outputReserve: 128,
              roles: [
                if (model != null)
                  TaskRole(
                    name: 'audit',
                    model: model,
                    instructions: 'Inspect the fixture.',
                    prices: zeroPrices,
                    tools: revoked
                        ? const []
                        : ['task_list', if (linked) 'read_file'],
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
          bool revoked = false,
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
                return environment(model, revoked: revoked);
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
        final firstId = nested
            ? initialReceipts.single['taskId'] as String
            : waitingTask;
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
        expect(
          initialRequests,
          linked
              ? ['bound:A', 'bound:A']
              : ['read:parent', if (nested) 'inspect:A'],
        );
        recovering = true;
        final restored = await open();
        addTearDown(restored.close);
        final worker = restored.orchestrator!;
        Iterable<Json> auditEvents() => taskStore.data.values.single.rows.where(
          (row) => row['childTask'] == firstId,
        );
        final originalAuditEvents = auditEvents().toList();
        final firstReceipt = worker.statusFor(owner, firstId);
        expect(firstReceipt['output'], 'done');
        if (linked) {
          expect(firstReceipt['subagentSessionId'], firstId);
          expect(firstReceipt['progress'], {'completedTools': 1});
          final outer = worker.statusFor(owner, waitingTask);
          expect(outer['workspace'], workspaceLink!.path);
          expect(outer['fileRoot'], workspace!.resolveSymbolicLinksSync());
          expect(firstReceipt['fileRoot'], outer['fileRoot']);
          File('${workspace.path}/note').writeAsStringSync('modified');
        }
        final session = DurableSession.stored(repository, engine: restored);
        addTearDown(session.close);
        Future<void> resume(
          String? model, {
          bool extend = false,
          bool revoked = false,
        }) async {
          var result = await submit(
            session,
            model,
            extend: extend,
            revoked: revoked,
          );
          while (result.status == 'paused') {
            await drain(worker, (await session.read()).pause!['taskWait']);
            result = await submit(session, model, revoked: revoked);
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
        for (final (changed, revoked) in [
          ('B', false),
          (null, false),
          ('A', true),
        ]) {
          ToolFailure? refusal;
          try {
            await resume(changed, extend: true, revoked: revoked);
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
        if (linked) {
          final originalTaskRows = taskStore.data.values.single.rows.toList();
          final other = Directory('${workspace!.parent.path}/other')
            ..createSync();
          workspaceLink!.updateSync(other.path);
          await expectLater(
            resume('A'),
            throwsA(
              isA<ToolFailure>().having(
                (e) => e.reason,
                'reason',
                'workspaceChanged',
              ),
            ),
          );
          expect(await repository.history(), originalHistory);
          expect((await session.read()).pause, pause);
          expect(taskStore.data.values.single.rows, originalTaskRows);
          expect(worker.statusFor(owner, firstId), firstReceipt);
          expect(recoveryTraffic, 0);
          workspaceLink.updateSync(workspace.path);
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
        expect(extensionRequests.toSet(), hasLength(4));
        expect(extensions.map((row) => row['requestId']).toSet(), {
          extensionRequests.last,
        });
        expect(recoveryRequests, linked ? isEmpty : ['inspect:A']);
        expect(recoveryReceipts.single['taskId'], firstId);
        expect(worker.statusFor(owner, firstId), firstReceipt);
        if (linked) {
          expect(recoveryReceipts.single, initialReceipts.single);
          expect(auditEvents(), originalAuditEvents);
          expect(recoveryTraffic, 2);
        }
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
        hostPolicy: _AskBeforeTool(),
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
