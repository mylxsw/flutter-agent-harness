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
  ApprovalResponse? _decision;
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
    _decision = decision;
    _expiry?.cancel();
    _result.complete(decision);
  }
}

/// Owns approval tickets in one engine isolate. Hosts send all submissions to
/// that isolate. A transition commits synchronously before any await or event.
final class ApprovalCoordinator {
  ApprovalCoordinator({DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;
  final DateTime Function() _clock;
  final _random = Random.secure();
  final _requests = <String, ApprovalRequest>{};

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
    _requests[id] = request;
    final remaining = request.expiresAt.difference(_clock());
    if (remaining <= Duration.zero) {
      request._finish(ApprovalStatus.expired);
    } else {
      request._expiry = Timer(remaining, () {
        if (request.status == ApprovalStatus.pending) {
          request._finish(ApprovalStatus.expired);
        }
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
    final request = _requests[approvalId];
    if (request == null ||
        request.payloadDigest != payloadDigest ||
        request.origin != origin) {
      return ApprovalReceipt.invalid;
    }
    _expire(request);
    return switch (request.status) {
      ApprovalStatus.expired => ApprovalReceipt.expired,
      ApprovalStatus.cancelled => ApprovalReceipt.cancelled,
      ApprovalStatus.approved || ApprovalStatus.denied =>
        request._decision == response
            ? ApprovalReceipt.duplicate
            : ApprovalReceipt.conflict,
      ApprovalStatus.pending => _apply(request, response),
    };
  }

  ApprovalReceipt _apply(ApprovalRequest request, ApprovalResponse response) {
    if (response.grant != 'deny' && !request.offers.contains(response.grant)) {
      return ApprovalReceipt.invalid;
    }
    request._finish(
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
      request._finish(ApprovalStatus.expired);
    }
  }

  void cancel(ApprovalRequest request) {
    if (identical(_requests[request.approvalId], request)) {
      _expire(request);
      if (request.status == ApprovalStatus.pending) {
        request._finish(ApprovalStatus.cancelled);
      }
    }
  }

  /// Hosts can release completed receipts when their session is unloaded.
  void forget(ApprovalRequest request) {
    cancel(request);
    if (identical(_requests[request.approvalId], request)) {
      _requests.remove(request.approvalId);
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
