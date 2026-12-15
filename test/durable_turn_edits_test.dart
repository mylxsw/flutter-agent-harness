import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/harness.dart';
import 'package:flutter_agent_harness/model.dart' show ModelCredentialSource;
import 'package:test/test.dart';

import '../example/portable.dart' show ExampleStore;

class _Client implements ModelClient {
  _Client(this.adapter, this.respond);
  @override
  final String adapter;
  final Stream<ModelDelta> Function(Cancellation) respond;
  final requests = <List<Json>>[];
  final schemas = <Map<String, Json>>[];

  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> tools,
    Cancellation cancel,
  ) {
    requests.add(history);
    schemas.add(tools);
    return respond(cancel);
  }
}

class _CredentialClient extends _Client implements ModelCredentialSource {
  _CredentialClient(this.credential)
    : super('protected', (_) async* {
        yield ThinkingDelta('private reasoning');
        yield TextDelta('Answer contains $credential.');
        yield ResponseModelReported('provider name with $credential');
        yield AttemptCompleted('endTurn', 'stop');
      });

  final String credential;

  @override
  Iterable<String> get credentialValues => [credential];
}

_Client _answer(String text, {String adapter = 'first', Json? usage}) =>
    _Client(adapter, (_) async* {
      yield TextDelta(text);
      yield ResponseModelReported('$adapter-reported');
      if (usage != null) yield UsageReported(usage);
      yield AttemptCompleted('endTurn', 'stop');
    });

List<(String, Object?)> _messages(List<Json> history) => [
  for (final m in history) (m['role'] as String, m['text']),
];

Future<TurnOutcome> _submit(
  DurableSession session,
  String question,
  ModelClient client, {
  Map<String, Tool> tools = const {},
  String? request,
}) => session.submit(
  request ?? question,
  question,
  null,
  (_) async => true,
  client: client,
  tools: tools,
);

Matcher _modelError(String kind) =>
    isA<ModelError>().having((error) => error.kind, 'kind', kind);

void main() {
  for (final file in [true, false]) {
    group(file ? 'file repository' : 'asynchronous repository', () {
      late DurableSession session;
      late DurableSession Function() reopen;
      late Future<DurableSession> Function(int) branch;
      late ExampleStore? db;

      setUp(() async {
        if (file) {
          db = null;
          final root = await Directory.systemTemp.createTemp('reply-edits-');
          addTearDown(() => root.delete(recursive: true));
          final workspace = Directory('${root.path}/workspace')..createSync();
          final store = SessionStore(Directory('${root.path}/sessions'));
          final directory = store.create(workspace);
          final id = directory.uri.pathSegments.where((s) => s.isNotEmpty).last;
          reopen = () => DurableSession(directory, store: store);
          branch = (seq) async =>
              DurableSession(store.branch(workspace, id, seq), store: store);
        } else {
          db = ExampleStore();
          final sessions = Sessions(db!);
          final id = await sessions.create();
          reopen = () => DurableSession.stored(sessions.session(id));
          branch = (seq) async => DurableSession.stored(
            sessions.session(await sessions.branch(id, seq)),
          );
        }
        session = reopen();
        addTearDown(() async {
          await session.close();
          expect(db?.owners ?? {}, isEmpty);
        });
      });

      test(
        'replaces in place using the effective prefix and selected client',
        () async {
          final first = await _submit(
            session,
            'first question',
            _answer('first reply'),
          );
          final target = await _submit(
            session,
            'target question',
            _answer('old reply'),
          );
          final later = await _submit(
            session,
            'later question',
            _answer('later reply'),
          );
          final original = await session.read();
          final originalBranch = await branch(
            original.visibleTurns.last.answerSequence!,
          );
          addTearDown(originalBranch.close);

          await session.regenerate(
            runId: first.turnId,
            expectedSequence: original.sequence,
            client: _answer('edited first reply'),
            cancel: Cancellation(),
          );
          final before = await session.read();
          final chosen = _answer('new reply', adapter: 'selected');
          await session.regenerate(
            runId: target.turnId,
            expectedSequence: before.sequence,
            client: chosen,
            model: 'selected-configured',
            cancel: Cancellation(),
          );
          expect(chosen.schemas.single, isEmpty);
          expect(_messages(chosen.requests.single), [
            ('user', 'first question'),
            ('assistant', 'edited first reply'),
            ('user', 'target question'),
          ]);
          final edited = await session.read();
          expect(edited.events.take(original.events.length), original.events);
          expect(edited.visibleTurns.map((t) => t.runId), [
            first.turnId,
            target.turnId,
            later.turnId,
          ]);
          final replacement = edited.visibleTurns.elementAt(1);
          expect(replacement.answer, 'new reply');
          expect(replacement.adapter, 'selected');
          expect(replacement.model, 'selected-configured');
          expect(replacement.responseModel, 'selected-reported');
          expect(replacement.version, edited.sequence);
          expect(edited.finishes[target.turnId]!['answer'], 'old reply');
          expect(
            (await originalBranch.read()).visibleTurns.elementAt(1).answer,
            'old reply',
          );
          final editedBranch = await branch(replacement.answerSequence!);
          addTearDown(editedBranch.close);
          expect(
            (await editedBranch.read()).visibleTurns.elementAt(1).answer,
            'new reply',
          );

          final next = _answer('next reply');
          await _submit(session, 'next question', next);
          expect(_messages(next.requests.single), [
            ('user', 'first question'),
            ('assistant', 'edited first reply'),
            ('user', 'target question'),
            ('assistant', 'new reply'),
            ('user', 'later question'),
            ('assistant', 'later reply'),
            ('user', 'next question'),
          ]);
          expect(
            (await _submit(
              session,
              'target question',
              _answer('unused'),
            )).answer,
            'old reply',
          );
        },
      );

      test(
        'deletes an early reply, submits, restores after restart and submits again',
        () async {
          final early = await _submit(
            session,
            'early question',
            _answer('hidden-marker'),
          );
          await _submit(session, 'later question', _answer('later reply'));
          final before = await session.read();
          final operation = await session.deleteTurn(
            runId: early.turnId,
            expectedSequence: before.sequence,
          );
          final deleted = await session.read();
          expect(deleted.visibleTurns.first.answer, isNull);
          expect(deleted.visibleTurns.first.deleteOperationId, operation);
          expect(deleted.visibleTurns.first.userMessage, 'early question');
          expect(
            deleted.visibleTurns.first.version,
            greaterThan(before.visibleTurns.first.version),
          );
          await expectLater(
            session.undoDelete(
              operationId: operation,
              expectedSequence: before.sequence,
            ),
            throwsStateError,
          );
          await expectLater(
            session.undoDelete(
              operationId: early.turnId,
              expectedSequence: deleted.sequence,
            ),
            throwsStateError,
          );
          await expectLater(
            session.deleteTurn(
              runId: early.turnId,
              expectedSequence: deleted.sequence,
            ),
            throwsStateError,
          );

          final deletedBranch = await branch(deleted.sequence);
          addTearDown(deletedBranch.close);
          expect(
            (await deletedBranch.read()).visibleTurns.first.answer,
            isNull,
          );

          await session.close();
          session = reopen();
          final next = _answer('after deletion');
          await _submit(session, 'while deleted', next);
          expect(_messages(next.requests.single), [
            ('user', 'early question'),
            ('user', 'later question'),
            ('assistant', 'later reply'),
            ('user', 'while deleted'),
          ]);
          await session.undoDelete(
            operationId: operation,
            expectedSequence: (await session.read()).sequence,
          );
          final restored = await session.read();
          expect(restored.visibleTurns.first.answer, 'hidden-marker');
          expect(restored.visibleTurns.first.deleteOperationId, isNull);
          expect(restored.events.take(before.events.length), before.events);
          expect(
            (await deletedBranch.read()).visibleTurns.first.answer,
            isNull,
          );
          await expectLater(
            session.undoDelete(
              operationId: operation,
              expectedSequence: restored.sequence,
            ),
            throwsStateError,
          );
          final last = _answer('after undo');
          await _submit(session, 'after undo question', last);
          expect(_messages(last.requests.single), [
            ('user', 'early question'),
            ('assistant', 'hidden-marker'),
            ('user', 'later question'),
            ('assistant', 'later reply'),
            ('user', 'while deleted'),
            ('assistant', 'after deletion'),
            ('user', 'after undo question'),
          ]);
        },
      );

      test(
        'rejects invalid streams and settles failure and cancellation',
        () async {
          final turn = await _submit(session, 'question', _answer('stable'));
          Future<void> regenerate(
            ModelClient client, [
            Cancellation? cancel,
          ]) async {
            await session.regenerate(
              runId: turn.turnId,
              expectedSequence: (await session.read()).sequence,
              client: client,
              cancel: cancel ?? Cancellation(),
            );
          }

          var subscribe = 0;
          final error = _Client('bad', (_) async* {
            subscribe++;
            yield UsageReported({'inputTokens': 2, 'outputTokens': 3});
            yield TextDelta('invalid text');
            throw StateError('private diagnostic');
          });
          await expectLater(
            regenerate(error),
            throwsA(_modelError('protocol')),
          );
          expect(subscribe, 1);
          final tool = _Client('tool', (_) async* {
            yield CallFragment(0, '{}', name: 'never', id: 'remote-id');
            fail('tool stream should be cancelled');
          });
          await expectLater(regenerate(tool), throwsA(_modelError('toolUse')));
          await expectLater(
            regenerate(
              _Client('truncated', (_) async* {
                yield TextDelta('partial');
              }),
            ),
            throwsA(_modelError('truncatedStream')),
          );

          final active = Completer<void>(), stopped = Completer<void>();
          final stream = StreamController<ModelDelta>(
            onListen: active.complete,
            onCancel: stopped.complete,
          );
          addTearDown(stream.close);
          final cancel = Cancellation();
          final attempt = regenerate(
            _Client('pending', (_) => stream.stream),
            cancel,
          );
          await active.future;
          final current = await session.read();
          await expectLater(
            reopen().deleteTurn(
              runId: turn.turnId,
              expectedSequence: current.sequence,
            ),
            throwsA(isA<SessionBusy>()),
          );
          await expectLater(
            _submit(session, 'concurrent', _answer('unused')),
            throwsA(isA<SessionBusy>()),
          );
          final cancelled = expectLater(
            attempt,
            throwsA(_modelError('cancelled')),
          );
          if (file) {
            await session.close();
            session = reopen();
          } else {
            cancel.cancel();
          }
          await cancelled;
          expect(stopped.isCompleted, isTrue);
          final after = await session.read();
          expect(after.visibleTurns.single.answer, 'stable');
          expect(
            after.visibleTurns.single.version,
            after.finishes.values.single['sequence'],
          );
          expect(
            after.events.where((e) => e['type'] == 'budgetSettled'),
            hasLength(4),
          );
          expect(
            after.events.firstWhere(
              (e) => e['type'] == 'budgetSettled',
            )['actual']['tokens'],
            5,
          );
          expect(
            jsonEncode(after.events),
            isNot(contains('private diagnostic')),
          );
          expect(jsonEncode(after.events), isNot(contains('invalid text')));
          await expectLater(
            session.deleteTurn(
              runId: turn.turnId,
              expectedSequence: current.sequence,
            ),
            throwsStateError,
          );
        },
      );

      test(
        'deleting a tool-backed reply hides the complete tool group',
        () async {
          var executions = 0;
          final toolClient = _Client('tools', (_) async* {
            if (executions == 0) {
              yield TextDelta('hidden preamble');
              yield CallFragment(0, '{}', name: 'perform', id: 'provider-call');
              yield AttemptCompleted('toolUse', 'tool-calls');
            } else {
              yield TextDelta('tool-backed reply');
              yield AttemptCompleted('endTurn', 'stop');
            }
          });
          final turn = await _submit(
            session,
            'tool question',
            toolClient,
            tools: {
              'perform': Tool((_) {
                executions++;
                return {'marker': 'original tool result'};
              }),
            },
          );
          final before = await session.read();
          await expectLater(
            session.regenerate(
              runId: turn.turnId,
              expectedSequence: before.sequence,
              client: _answer('never used'),
              cancel: Cancellation(),
            ),
            throwsStateError,
          );
          final operation = await session.deleteTurn(
            runId: turn.turnId,
            expectedSequence: before.sequence,
          );
          final deleted = await session.read();
          expect(deleted.modelHistory(), [
            {'role': 'user', 'text': 'tool question'},
          ]);
          expect(
            deleted.calls.values.single['result']['marker'],
            'original tool result',
          );

          var queryCalls = 0;
          final query = _Client('search', (_) async* {
            if (queryCalls++ == 0) {
              yield CallFragment(
                0,
                '{"query":"hidden preamble","kinds":["assistant","toolResult"]}',
                name: 'history_search',
                id: 'search',
              );
              yield AttemptCompleted('toolUse', 'tool-calls');
            } else {
              yield TextDelta('checked');
              yield AttemptCompleted('endTurn', 'stop');
            }
          });
          await _submit(session, 'search history', query);
          final matches = query.requests.last.last['result']['matches'];
          expect(matches, isEmpty);

          await session.undoDelete(
            operationId: operation,
            expectedSequence: (await session.read()).sequence,
          );
          final next = _answer('after undo');
          await _submit(session, 'next', next);
          final toolMessages = next.requests.single.where(
            (m) => m['role'] == 'tool',
          );
          expect(
            toolMessages.first['result']['marker'],
            'original tool result',
          );
          expect(toolMessages.last['result']['status'], 'historyChanged');
          expect(executions, 1);
        },
      );

      test(
        'compaction and branch cutoffs follow the effective replies',
        () async {
          final old = 'old-compaction-marker ' * 80;
          final early = await _submit(session, 'early question', _answer(old));
          await _submit(
            session,
            'middle question',
            _answer('middle reply ' * 620),
          );
          await _submit(session, 'later question', _answer('later reply'));
          final firstCompact = await session.inspectContext(
            6500,
            256,
            null,
            compact: true,
          );
          expect(firstCompact['action'], 'compacted');
          final previous = await session.read();
          final oldBranch = await branch(
            previous.visibleTurns.last.answerSequence!,
          );
          addTearDown(oldBranch.close);
          final operation = await session.deleteTurn(
            runId: early.turnId,
            expectedSequence: previous.sequence,
          );
          final after = await session.read();
          final newBranch = await branch(after.sequence);
          addTearDown(newBranch.close);
          expect((await oldBranch.read()).visibleTurns.first.answer, old);
          final inspect = await newBranch.inspectContext(6500, 256, null);
          expect(inspect['latestCompaction'], isNull);
          final newCompact = await newBranch.inspectContext(
            6500,
            256,
            null,
            compact: true,
          );
          expect(newCompact['action'], 'compacted');
          final next = _answer('continued branch');
          await _submit(newBranch, 'new branch question', next);
          final context = jsonEncode(next.requests.single);
          expect(context, contains('conversation-summary'));
          expect(context, isNot(contains('old-compaction-marker')));
          expect(
            (await newBranch.read()).visibleTurns.first.deleteOperationId,
            operation,
          );
          expect((await session.read()).sequence, after.sequence);
        },
      );

      test(
        'honors session budget and blocks edits while a turn is paused',
        () async {
          final early = await _submit(session, 'early', _answer('old'));
          await session.setBudget('cap', 100, null, null);
          final expensive = _answer('unreachable');
          await expectLater(
            session.regenerate(
              runId: early.turnId,
              expectedSequence: (await session.read()).sequence,
              client: expensive,
              cancel: Cancellation(),
              outputReserve: 200,
            ),
            throwsA(_modelError('tokenBudget')),
          );
          expect(expensive.requests, isEmpty);

          final paused = await session.submit(
            'pause',
            'pause',
            (_, _) async => Reply.call('wait', {}),
            (_) async => true,
            tools: {
              'wait': Tool(
                (_) => {},
                prepare: (_, _) {
                  throw const ToolSuspension('awaitingTasks', {});
                },
              ),
            },
          );
          expect(paused.status, 'paused');
          final snapshot = await session.read();
          await expectLater(
            session.deleteTurn(
              runId: early.turnId,
              expectedSequence: snapshot.sequence,
            ),
            throwsStateError,
          );
          expect((await session.read()).events, snapshot.events);
        },
      );

      test(
        'redacts regenerated text and model evidence and preserves audit on undo',
        () async {
          final seed = await _submit(session, 'question', _answer('old'));
          const fake = 'regeneration-fixture-value';
          await session.regenerate(
            runId: seed.turnId,
            expectedSequence: (await session.read()).sequence,
            client: _CredentialClient(fake),
            cancel: Cancellation(),
          );
          final regenerated = await session.read();
          expect(
            regenerated.visibleTurns.first.answer,
            'Answer contains [redacted].',
          );
          expect(
            regenerated.visibleTurns.first.responseModel,
            'provider name with [redacted]',
          );
          expect(jsonEncode(regenerated.events), isNot(contains(fake)));
          expect(
            jsonEncode(regenerated.events),
            isNot(contains('private reasoning')),
          );
          final operation = await session.deleteTurn(
            runId: seed.turnId,
            expectedSequence: regenerated.sequence,
          );
          await session.undoDelete(
            operationId: operation,
            expectedSequence: (await session.read()).sequence,
          );
          final restored = await session.read();
          expect(
            restored.visibleTurns.first.answer,
            regenerated.visibleTurns.first.answer,
          );
          expect(
            restored.events.take(regenerated.events.length),
            regenerated.events,
          );
        },
      );

      if (!file) {
        test(
          'a failed asynchronous edit append preserves the old reply',
          () async {
            final turn = await _submit(session, 'question', _answer('old'));
            final before = await session.read();
            db!.beforeCommit = (batch) async {
              if (batch.rows.any((e) => e['type'] == 'replyRegenerated')) {
                throw StateError('append failed');
              }
            };
            await expectLater(
              session.regenerate(
                runId: turn.turnId,
                expectedSequence: before.sequence,
                client: _answer('replacement'),
                cancel: Cancellation(),
              ),
              throwsStateError,
            );
            expect((await session.read()).visibleTurns.first.answer, 'old');
            expect(db!.owners, isEmpty);
            db!.beforeCommit = null;
            await session.regenerate(
              runId: turn.turnId,
              expectedSequence: (await session.read()).sequence,
              client: _answer('confirmed replacement'),
              cancel: Cancellation(),
            );
            expect(
              (await session.read()).visibleTurns.first.answer,
              'confirmed replacement',
            );
          },
        );

        test(
          'cancellation during asynchronous settlement prevents replacement',
          () async {
            final turn = await _submit(session, 'question', _answer('old'));
            final entered = Completer<void>(), resume = Completer<void>();
            db!.beforeCommit = (batch) async {
              if (batch.rows.any((e) => e['type'] == 'budgetSettled')) {
                entered.complete();
                await resume.future;
              }
            };
            final cancel = Cancellation();
            final pending = session.regenerate(
              runId: turn.turnId,
              expectedSequence: (await session.read()).sequence,
              client: _answer('replacement'),
              cancel: cancel,
            );
            final rejected = expectLater(
              pending,
              throwsA(_modelError('cancelled')),
            );
            await entered.future;
            cancel.cancel();
            resume.complete();
            await rejected;
            expect((await session.read()).visibleTurns.first.answer, 'old');
            expect(db!.owners, isEmpty);
          },
        );
      }
    });
  }
}
