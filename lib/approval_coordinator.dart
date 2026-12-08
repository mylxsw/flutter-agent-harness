import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

enum ApprovalStatus { pending, approved, denied, expired, cancelled }

enum ApprovalReceipt {
  applied,
  duplicate,
  conflict,
  invalid,
  expired,
  cancelled,
}

typedef ApprovalOrigin = ({String sessionId, String runId, String toolCallId});
typedef ApprovalResponse = ({String grant, String? reason});

final class ApprovalRequest {
  ApprovalRequest._(
    this.approvalId,
    this.payloadDigest,
    this.expiresAt,
    this.origin,
    this.offers,
  );

  final String approvalId, payloadDigest;
  final DateTime expiresAt;
  final ApprovalOrigin origin;
  final Set<String> offers;
  final _result = Completer<ApprovalResponse?>();
  ApprovalStatus _status = ApprovalStatus.pending;
  Timer? _expiry;

  ApprovalStatus get status => _status;
  Future<ApprovalResponse?> get result => _result.future;

  Map<String, Object> get envelope => {
    'approvalId': approvalId,
    'payloadDigest': payloadDigest,
    'expiresAt': expiresAt.toIso8601String(),
    'origin': {
      'sessionId': origin.sessionId,
      'runId': origin.runId,
      'toolCallId': origin.toolCallId,
    },
  };

  void _finish(ApprovalStatus status, [ApprovalResponse? decision]) {
    _status = status;
    _expiry?.cancel();
    _result.complete(decision);
  }
}

/// Owns approval tickets in one engine isolate. Hosts send all submissions to
/// that isolate. A transition commits synchronously before any await or event.
final class ApprovalCoordinator {
  /// Retain receipts for the most recently settled tickets, separately from
  /// pending work. A ticket outside the receipt window is no longer valid.
  ApprovalCoordinator({DateTime Function()? clock, this.completedLimit = 1024})
    : _clock = clock ?? DateTime.now {
    if (completedLimit < 1) {
      throw ArgumentError.value(
        completedLimit,
        'completedLimit',
        'Must be positive',
      );
    }
  }

  final int completedLimit;
  final DateTime Function() _clock;
  final _random = Random.secure();
  final _pending = <String, ApprovalRequest>{};
  final _completed =
      <
        String,
        ({
          String payloadDigest,
          ApprovalOrigin origin,
          ApprovalStatus status,
          String? decisionDigest,
        })
      >{};

  ApprovalRequest open({
    required ApprovalOrigin origin,
    required Map<String, Object?> payload,
    required Iterable<String> offers,
    required DateTime expiresAt,
  }) {
    final id = List.generate(
      16,
      (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    final request = ApprovalRequest._(
      id,
      sha256.convert(utf8.encode(jsonEncode(_canonical(payload)))).toString(),
      expiresAt.toUtc(),
      origin,
      Set.unmodifiable(offers),
    );
    _pending[id] = request;
    final remaining = request.expiresAt.difference(_clock());
    if (remaining <= Duration.zero) {
      _finish(request, ApprovalStatus.expired);
    } else {
      request._expiry = Timer(remaining, () {
        _finish(request, ApprovalStatus.expired);
      });
    }
    return request;
  }

  ApprovalReceipt submit({
    required String approvalId,
    required String payloadDigest,
    required ApprovalOrigin origin,
    required ApprovalResponse response,
  }) {
    final request = _pending[approvalId];
    if (request != null) {
      if (request.payloadDigest != payloadDigest || request.origin != origin) {
        return ApprovalReceipt.invalid;
      }
      _expire(request);
      if (request.status == ApprovalStatus.pending)
        return _apply(request, response);
    }
    final receipt = _completed[approvalId];
    if (receipt == null ||
        receipt.payloadDigest != payloadDigest ||
        receipt.origin != origin) {
      return ApprovalReceipt.invalid;
    }
    return switch (receipt.status) {
      ApprovalStatus.expired => ApprovalReceipt.expired,
      ApprovalStatus.cancelled => ApprovalReceipt.cancelled,
      ApprovalStatus.approved || ApprovalStatus.denied =>
        receipt.decisionDigest == _digestResponse(response)
            ? ApprovalReceipt.duplicate
            : ApprovalReceipt.conflict,
      ApprovalStatus.pending => ApprovalReceipt.invalid,
    };
  }

  void _finish(
    ApprovalRequest request,
    ApprovalStatus status, [
    ApprovalResponse? decision,
  ]) {
    if (!identical(_pending[request.approvalId], request)) return;
    _pending.remove(request.approvalId);
    request._finish(status, decision);
    _completed[request.approvalId] = (
      payloadDigest: request.payloadDigest,
      origin: request.origin,
      status: status,
      decisionDigest: decision == null ? null : _digestResponse(decision),
    );
    if (_completed.length > completedLimit) {
      _completed.remove(_completed.keys.first);
    }
  }

  String _digestResponse(ApprovalResponse decision) => sha256
      .convert(utf8.encode(jsonEncode([decision.grant, decision.reason])))
      .toString();

  ApprovalReceipt _apply(ApprovalRequest request, ApprovalResponse response) {
    if (response.grant != 'deny' && !request.offers.contains(response.grant)) {
      return ApprovalReceipt.invalid;
    }
    _finish(
      request,
      response.grant == 'deny'
          ? ApprovalStatus.denied
          : ApprovalStatus.approved,
      response,
    );
    return ApprovalReceipt.applied;
  }

  void _expire(ApprovalRequest request) {
    if (request.status == ApprovalStatus.pending &&
        !_clock().isBefore(request.expiresAt)) {
      _finish(request, ApprovalStatus.expired);
    }
  }

  void cancel(ApprovalRequest request) {
    if (!identical(_pending[request.approvalId], request)) return;
    _expire(request);
    _finish(request, ApprovalStatus.cancelled);
  }

  /// Cancel a pending ticket, if any, and release its receipt.
  void forget(ApprovalRequest request) {
    cancel(request);
    final receipt = _completed[request.approvalId];
    if (receipt?.origin == request.origin &&
        receipt?.payloadDigest == request.payloadDigest) {
      _completed.remove(request.approvalId);
    }
  }
}

Object? _canonical(Object? value) {
  if (value is Map<String, Object?>) {
    return {
      for (final key in value.keys.toList()..sort())
        key: _canonical(value[key]),
    };
  }
  if (value is List) return value.map(_canonical).toList();
  return value;
}
