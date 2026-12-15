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
      late DurableSession Function({
        HarnessEngine? engine,
        String Function(String)? redactJournal,
      })
      reopen;
      late Future<DurableSession> Function(int, {DurableSession? from}) branch;
      late SessionStore? fileStore;
      late ExampleStore? db;

      setUp(() async {
        if (file) {
          db = null;
          final root = await Directory.systemTemp.createTemp('reply-edits-');
          addTearDown(() => root.delete(recursive: true));
          final workspace = Directory('${root.path}/workspace')..createSync();
          final store = fileStore = SessionStore(
            Directory('${root.path}/sessions'),
          );
          final directory = store.create(workspace);
          final id = directory.uri.pathSegments.where((s) => s.isNotEmpty).last;
          reopen = ({engine, redactJournal}) => DurableSession(
            directory,
            store: store,
            engine: engine,
            redactJournal: redactJournal,
          );
          branch = (seq, {from}) async {
            final source =
                (await from?.read())?.events.first['sessionId'] as String? ??
                id;
            return DurableSession(
              store.branch(workspace, source, seq),
              store: store,
            );
          };
        } else {
          fileStore = null;
          db = ExampleStore();
          final sessions = Sessions(db!);
          final id = await sessions.create();
          reopen = ({engine, redactJournal}) => DurableSession.stored(
            sessions.session(id),
            engine: engine,
            redactJournal: redactJournal,
          );
          branch = (seq, {from}) async {
            final source =
                (await from?.read())?.events.first['sessionId'] as String? ??
                id;
            return DurableSession.stored(
              sessions.session(await sessions.branch(source, seq)),
            );
          };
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

      test(
        'all visible reply cutoffs support nested branches and capped edits',
        () async {
          await session.setBudget('cap', 20000, null, null);
          final source = await _submit(
            session,
            'original question',
            _answer('original answer'),
          );
          var snapshot = await session.read();
          final cuts = [
            (
              snapshot.visibleTurns.single.answerSequence!,
              'original answer' as String?,
            ),
          ];
          await session.regenerate(
            runId: source.turnId,
            expectedSequence: snapshot.sequence,
            client: _answer('edited answer'),
            cancel: Cancellation(),
          );
          snapshot = await session.read();
          cuts.add((
            snapshot.visibleTurns.single.answerSequence!,
            'edited answer',
          ));
          final deleted = await session.deleteTurn(
            runId: source.turnId,
            expectedSequence: snapshot.sequence,
          );
          snapshot = await session.read();
          cuts.add((snapshot.visibleTurns.single.version, null));
          await session.undoDelete(
            operationId: deleted,
            expectedSequence: snapshot.sequence,
          );
          snapshot = await session.read();
          cuts.add((
            snapshot.visibleTurns.single.answerSequence!,
            'edited answer',
          ));

          final legacyCut =
              snapshot.events.firstWhere(
                    (e) =>
                        e['type'] == 'modelResponded' &&
                        e['runId'] == source.turnId,
                  )['sequence']
                  as int;
          final legacyChild = await branch(legacyCut);
          addTearDown(legacyChild.close);
          final legacy = await legacyChild.read();
          expect(legacy.visibleTurns.single.answerSequence, legacyCut);
          await expectLater(
            branch(
              legacy.finishes[source.turnId]!['sequence'],
              from: legacyChild,
            ),
            throwsFormatException,
          );
          final legacyGrandchild = await branch(legacyCut, from: legacyChild);
          addTearDown(legacyGrandchild.close);
          expect(
            (await legacyGrandchild.read()).visibleTurns.single.answer,
            'original answer',
          );

          for (final (cut, expected) in cuts) {
            final child = await branch(cut);
            addTearDown(child.close);
            final inherited = await branch(cut, from: child);
            addTearDown(inherited.close);
            expect(
              (await inherited.read()).visibleTurns.single.answer,
              expected,
            );
            final next = await _submit(
              child,
              'next question',
              _answer('next answer'),
            );
            expect(next.status, 'completed');

            final childState = await child.read();
            final grandchild = await branch(
              childState.visibleTurns.last.answerSequence!,
              from: child,
            );
            addTearDown(grandchild.close);
            final before = await grandchild.read();
            await grandchild.regenerate(
              runId: next.turnId,
              expectedSequence: before.sequence,
              client: _answer('new descendant answer'),
              cancel: Cancellation(),
            );
            final result = await grandchild.read();
            expect(result.visibleTurns.first.answer, expected);
            expect(result.visibleTurns.last.answer, 'new descendant answer');
            expect(
              result.events.where((e) => e['type'] == 'sessionBranched'),
              hasLength(2),
            );
          }
        },
      );

      test(
        'pending follow-ups block all edits until consumed or discarded',
        () async {
          final target = await _submit(
            session,
            'original question',
            _answer('original answer'),
          );
          final hidden = await _submit(
            session,
            'other question',
            _answer('other answer'),
          );
          final operation = await session.deleteTurn(
            runId: hidden.turnId,
            expectedSequence: (await session.read()).sequence,
          );
          await session.queueAsync('next question', requestId: 'queue');
          await session.close();
          session = reopen();
          final pending = await session.read();
          final client = _answer('replacement');
          await expectLater(
            session.regenerate(
              runId: target.turnId,
              expectedSequence: pending.sequence,
              client: client,
              cancel: Cancellation(),
            ),
            throwsStateError,
          );
          await expectLater(
            session.deleteTurn(
              runId: target.turnId,
              expectedSequence: pending.sequence,
            ),
            throwsStateError,
          );
          await expectLater(
            session.undoDelete(
              operationId: operation,
              expectedSequence: pending.sequence,
            ),
            throwsStateError,
          );
          expect(client.requests, isEmpty);
          expect((await session.read()).events, pending.events);

          final next = await _submit(
            session,
            'next question',
            _answer('next answer'),
            request: 'queue',
          );
          expect(next.status, 'completed');
          // A completed queue receipt still permits regeneration of that turn.
          await session.regenerate(
            runId: next.turnId,
            expectedSequence: (await session.read()).sequence,
            client: client,
            cancel: Cancellation(),
          );
          expect(client.requests.single.last['text'], 'next question');

          final discarded = await session.queueAsync(
            'never sent',
            requestId: 'discard',
          );
          await session.discardInput(discarded['inputId'], 'discard-receipt');
          await session.undoDelete(
            operationId: operation,
            expectedSequence: (await session.read()).sequence,
          );
          await session.deleteTurn(
            runId: target.turnId,
            expectedSequence: (await session.read()).sequence,
          );
          expect((await session.read()).visibleTurns.map((t) => t.answer), [
            null,
            'other answer',
            'replacement',
          ]);
        },
      );

      test(
        'refuses regeneration of redacted direct and queued questions after reopening',
        () async {
          const sensitive = 'redaction-fixture-marker';
          await session.close();
          session = reopen(
            redactJournal: (value) => value.replaceAll(sensitive, '[redacted]'),
          );
          final directClient = _answer('direct answer');
          final direct = await _submit(
            session,
            'Direct $sensitive',
            directClient,
            request: 'direct',
          );
          expect(
            directClient.requests.single.last['text'],
            'Direct $sensitive',
          );
          final received = Completer<Json>();
          final runner = _Client('queue-source', (_) async* {
            received.complete(
              await session.queueAsync(
                'Queued $sensitive',
                requestId: 'protected-queue',
              ),
            );
            yield TextDelta('starter');
            yield AttemptCompleted('endTurn', 'stop');
          });
          await _submit(session, 'queue starter', runner);
          final receipt = await received.future;
          expect(receipt['inputTextSha256'], isA<String>());
          final queued = await _submit(
            session,
            'Queued $sensitive',
            _answer('queued answer'),
            request: 'protected-queue',
          );
          await session.setBudget('cap', 20000, null, null);
          await session.close();
          session = reopen();

          final before = await session.read();
          final client = _answer('unused');
          expect(before.starts[queued.turnId]!['inputId'], receipt['inputId']);
          for (final (turn, text, reply) in [
            (direct, 'Direct [redacted]', 'direct answer'),
            (queued, 'Queued [redacted]', 'queued answer'),
          ]) {
            expect(
              before.starts[turn.turnId]!['requestInputSha256'],
              isA<String>(),
            );
            final visible = before.visibleTurns.singleWhere(
              (t) => t.runId == turn.turnId,
            );
            expect(visible.userMessage, text);
            expect(visible.answer, reply);
            await expectLater(
              session.regenerate(
                runId: turn.turnId,
                expectedSequence: before.sequence,
                client: client,
                cancel: Cancellation(),
              ),
              throwsA(
                isA<StateError>().having(
                  (e) => e.message,
                  'message',
                  'Original message is unavailable for regeneration',
                ),
              ),
            );
          }
          expect(client.requests, isEmpty);
          expect((await session.read()).events, before.events);
          expect(jsonEncode(before.events), isNot(contains(sensitive)));
        },
      );

      test(
        'a completed legacy turn without an input digest still regenerates',
        () async {
          final run = newId();
          final writer = await session.repository.open();
          try {
            writer.record({
              'type': 'runStarted',
              'runId': run,
              'requestId': 'legacy',
              'message': 'legacy question',
            });
            writer.record({
              'type': 'runFinished',
              'runId': run,
              'status': 'completed',
              'answer': 'legacy answer',
            });
          } finally {
            await writer.close();
          }
          final client = _answer('replacement');
          await session.regenerate(
            runId: run,
            expectedSequence: (await session.read()).sequence,
            client: client,
            cancel: Cancellation(),
          );
          expect(client.requests.single.single['text'], 'legacy question');
          expect(
            (await session.read()).visibleTurns.single.answer,
            'replacement',
          );
        },
      );

      if (file) {
        test(
          'capped regeneration fences the standalone file task ledger through teardown',
          () async {
            final target = await _submit(session, 'question', _answer('old'));
            await session.setBudget('cap', 20000, null, null);
            final before = await session.read();
            Future<void> regenerate(ModelClient client, Cancellation cancel) =>
                session.regenerate(
                  runId: target.turnId,
                  expectedSequence: before.sequence,
                  client: client,
                  cancel: cancel,
                );

            final owner = HarnessEngine(taskDirectory: fileStore!.directory);
            addTearDown(owner.close);
            expect(owner.orchestrator, isNotNull);
            final blocked = _answer('unused');
            await expectLater(
              regenerate(blocked, Cancellation()),
              throwsA(isA<SessionBusy>()),
            );
            expect(blocked.requests, isEmpty);
            expect((await session.read()).events, before.events);
            await owner.close();

            final entered = Completer<void>();
            final cancel = Cancellation();
            final stream = StreamController<ModelDelta>(
              onListen: entered.complete,
            );
            addTearDown(stream.close);
            final pending = regenerate(
              _Client('blocked-model', (_) => stream.stream),
              cancel,
            );
            final cancelled = expectLater(
              pending,
              throwsA(_modelError('cancelled')),
            );
            await entered.future;
            final other = HarnessEngine(taskDirectory: fileStore!.directory);
            addTearDown(other.close);
            try {
              expect(() => other.orchestrator, throwsA(isA<SessionBusy>()));
            } finally {
              await session.close();
            }
            expect(other.orchestrator, isNotNull);
            await other.close();
            await cancelled;
            session = reopen();
            final failure = _Client('failed-model', (_) async* {
              throw const ModelError('protocol');
            });
            final latest = await session.read();
            await expectLater(
              session.regenerate(
                runId: target.turnId,
                expectedSequence: latest.sequence,
                client: failure,
                cancel: Cancellation(),
                outputReserve: 16,
              ),
              throwsA(_modelError('protocol')),
            );
            final reopenedOwner = HarnessEngine(
              taskDirectory: fileStore!.directory,
            );
            addTearDown(reopenedOwner.close);
            expect(reopenedOwner.orchestrator, isNotNull);
            expect((await session.read()).visibleTurns.single.answer, 'old');
          },
        );
      } else {
        test(
          'capped regeneration waits for pending asynchronous task charges to commit',
          () async {
            final ledgerStore = ExampleStore();
            final engine = await HarnessEngine.stored(
              ledgerStore,
              namespace: 'reply-edits',
            );
            addTearDown(engine.close);
            await session.close();
            session = reopen(engine: engine);
            final target = await _submit(session, 'question', _answer('old'));
            await session.setBudget('cap', 100, null, null);
            final tasks = engine.orchestrator!.tasks;
            final id = newId();
            tasks.recordBudget(target.turnId, {
              'type': 'budgetReserved',
              'reservationId': id,
              'tokens': 100,
            });
            await tasks.flush();

            final entered = Completer<void>(), commit = Completer<void>();
            ledgerStore.beforeCommit = (batch) async {
              if (batch.rows.any((row) => row['type'] == 'budgetSettled')) {
                entered.complete();
                await commit.future;
              }
            };
            tasks.recordBudget(target.turnId, {
              'type': 'budgetSettled',
              'reservationId': id,
              'actual': {'tokens': 5},
            });
            final client = _answer('after accounting');
            final before = await session.read();
            final editing = session.regenerate(
              runId: target.turnId,
              expectedSequence: before.sequence,
              client: client,
              cancel: Cancellation(),
              outputReserve: 16,
            );
            // If regeneration returns before starting the task flush, fail
            // immediately instead of waiting for a barrier it never reached.
            try {
              await Future.any([entered.future, editing]);
              expect(entered.isCompleted, isTrue);
              expect(client.requests, isEmpty);
              expect((await session.read()).events, before.events);
            } finally {
              commit.complete();
            }
            await editing;
            expect(
              (await session.read()).visibleTurns.single.answer,
              'after accounting',
            );
          },
        );
      }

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
