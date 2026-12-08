import 'dart:async';

import 'package:flutter_agent_harness/engine.dart';
import 'package:test/test.dart';

const _origin = (sessionId: 'session', runId: 'run', toolCallId: 'call');

ApprovalReceipt _decide(
  ApprovalCoordinator approvals,
  ApprovalRequest request,
  String grant, {
  String? digest,
  ApprovalOrigin? origin,
  String? reason,
}) => approvals.submit(
  approvalId: request.approvalId,
  payloadDigest: digest ?? request.payloadDigest,
  origin: origin ?? request.origin,
  response: (grant: grant, reason: reason),
);

void main() {
  test(
    'binds approval to the canonical payload, origin and offered grants',
    () async {
      final approvals = ApprovalCoordinator();
      final expiry = DateTime.now().add(const Duration(minutes: 1));
      ApprovalRequest open(Json payload) => approvals.open(
        origin: _origin,
        payload: payload,
        offers: ['once'],
        expiresAt: expiry,
      );
      final first = open({
        'a': 1,
        'b': [
          {'x': 1, 'y': 2},
        ],
      });
      final same = open({
        'b': [
          {'y': 2, 'x': 1},
        ],
        'a': 1,
      });
      final changed = open({
        'a': 2,
        'b': [
          {'x': 1, 'y': 2},
        ],
      });
      addTearDown(() {
        for (final request in [first, same, changed]) {
          approvals.forget(request);
        }
      });
      expect(first.approvalId, isNot(same.approvalId));
      expect(first.payloadDigest, same.payloadDigest);
      expect(first.payloadDigest, isNot(changed.payloadDigest));
      expect(
        _decide(approvals, first, 'once', digest: changed.payloadDigest),
        ApprovalReceipt.invalid,
      );
      expect(
        _decide(
          approvals,
          first,
          'once',
          origin: (sessionId: 'other', runId: 'run', toolCallId: 'call'),
        ),
        ApprovalReceipt.invalid,
      );
      expect(_decide(approvals, first, 'workspace'), ApprovalReceipt.invalid);
      expect(first.status, ApprovalStatus.pending);
      expect(
        _decide(approvals, first, 'deny', reason: 'Keep the file.'),
        ApprovalReceipt.applied,
      );
      expect(first.status, ApprovalStatus.denied);
      expect(await first.result, (grant: 'deny', reason: 'Keep the file.'));
      expect(
        _decide(approvals, first, 'deny', reason: 'Keep the file.'),
        ApprovalReceipt.duplicate,
      );
      expect(
        _decide(approvals, first, 'deny', reason: 'Different reason.'),
        ApprovalReceipt.conflict,
      );
      expect(_decide(approvals, first, 'once'), ApprovalReceipt.conflict);
    },
  );

  test('expires at the deadline even before the timer callback runs', () async {
    var now = DateTime.utc(2026);
    final approvals = ApprovalCoordinator(clock: () => now);
    final deadline = now.add(const Duration(seconds: 1));
    final request = approvals.open(
      origin: _origin,
      payload: {},
      offers: ['once'],
      expiresAt: deadline,
    );
    now = deadline;
    expect(_decide(approvals, request, 'once'), ApprovalReceipt.expired);
    expect(request.status, ApprovalStatus.expired);
    expect(await request.result, isNull);
    expect(_decide(approvals, request, 'deny'), ApprovalReceipt.expired);
  });

  test(
    'evicts old completed receipts independently of pending tickets',
    () async {
      final approvals = ApprovalCoordinator(completedLimit: 2);
      ApprovalRequest open(int version) => approvals.open(
        origin: _origin,
        payload: {'version': version},
        offers: ['once'],
        expiresAt: DateTime.now().add(const Duration(minutes: 1)),
      );

      final pending = open(0);
      addTearDown(() => approvals.forget(pending));
      final first = open(1);
      final second = open(2);
      final third = open(3);

      expect(_decide(approvals, first, 'once'), ApprovalReceipt.applied);
      expect(
        _decide(approvals, second, 'deny', reason: 'wait'),
        ApprovalReceipt.applied,
      );
      approvals.cancel(third);

      expect(_decide(approvals, first, 'once'), ApprovalReceipt.invalid);
      expect(first.status, ApprovalStatus.approved);
      expect(
        _decide(approvals, second, 'deny', reason: 'wait'),
        ApprovalReceipt.duplicate,
      );
      expect(
        _decide(approvals, second, 'deny', reason: 'other'),
        ApprovalReceipt.conflict,
      );
      expect(_decide(approvals, third, 'once'), ApprovalReceipt.cancelled);
      expect(pending.status, ApprovalStatus.pending);
      expect(_decide(approvals, pending, 'once'), ApprovalReceipt.applied);
      expect(await pending.result, (grant: 'once', reason: null));
      expect(
        _decide(approvals, second, 'deny', reason: 'wait'),
        ApprovalReceipt.invalid,
      );
      expect(_decide(approvals, pending, 'once'), ApprovalReceipt.duplicate);
    },
  );

  for (final cancel in [false, true]) {
    test(
      'embedded run applies the winning approval once (cancel: $cancel)',
      () async {
        final engine = HarnessEngine(externalApprovals: true);
        final token = Cancellation();
        final log = MemoryLog();
        final requested = Completer<Json>();
        var writes = 0;
        final work = engine.execute(
          Run(
            log: log,
            cancellation: token,
            model: (history, _) async => history.last['role'] == 'tool'
                ? Reply.answer('Finished')
                : Reply.call('write', {'value': 1}),
            tools: {
              'write': Tool((_) {
                writes++;
                return {'status': 'ok'};
              }, diff: (_) => '+new'),
            },
            observe: (event) {
              if (event['type'] == 'approvalRequested')
                requested.complete(event);
            },
          ),
          'write a value',
        );
        final event = await requested.future;
        final origin = event['origin'] as Json;
        ApprovalReceipt submit(String grant) => engine.approvals.submit(
          approvalId: event['approvalId'] as String,
          payloadDigest: event['payloadDigest'] as String,
          origin: (
            sessionId: origin['sessionId'] as String,
            runId: origin['runId'] as String,
            toolCallId: origin['toolCallId'] as String,
          ),
          response: (grant: grant, reason: null),
        );
        expect(
          DateTime.parse(event['expiresAt'] as String).isAfter(DateTime.now()),
          isTrue,
        );
        if (cancel) {
          token.cancel();
          expect(submit('once'), ApprovalReceipt.cancelled);
        } else {
          final receipts = await Future.wait([
            Future.microtask(() => submit('once')),
            Future.microtask(() => submit('once')),
            Future.microtask(() => submit('deny')),
          ]);
          expect(receipts, [
            ApprovalReceipt.applied,
            ApprovalReceipt.duplicate,
            ApprovalReceipt.conflict,
          ]);
        }
        expect(await work, cancel ? 'cancelled' : 'completed');
        expect(writes, cancel ? 0 : 1);
        expect(
          log.events.where((e) => e['type'] == 'approvalDecided'),
          hasLength(cancel ? 0 : 1),
        );
        expect(
          submit('once'),
          cancel ? ApprovalReceipt.cancelled : ApprovalReceipt.duplicate,
        );
      },
    );
  }

  test(
    'embedded host can answer locally and receives the bound approval',
    () async {
      final engine = HarnessEngine();
      final log = MemoryLog();
      var wrote = false;
      expect(
        await engine.execute(
          Run(
            log: log,
            model: (history, _) async => history.last['role'] == 'tool'
                ? Reply.answer('done')
                : Reply.call('write', {}),
            tools: {
              'write': Tool((_) {
                wrote = true;
                return {};
              }, diff: (_) => '+new'),
            },
            decideWithReason: (request) async {
              expect(request['approvalId'], isA<String>());
              expect(request['payloadDigest'], hasLength(64));
              return const ApprovalDecision('once');
            },
          ),
          'write',
        ),
        'completed',
      );
      expect(wrote, isTrue);
    },
  );
}
