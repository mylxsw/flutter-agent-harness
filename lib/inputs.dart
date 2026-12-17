import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'agent.dart';
import 'credential_redaction.dart';
import 'input_channel.dart';
import 'input_policy.dart';
import 'runtime.dart';
import 'session.dart';

class InputInbox {
  static const terminalSteering = 'terminal-steering';

  final Directory? _session;
  Directory get session => _session!;
  final SessionJournal? journal;
  final void Function(Json)? onReceive, onStatus;
  final String Function(String)? redactText;
  final Map<String, String> _liveText;
  InputInbox(
    this._session, {
    this.journal,
    this.onReceive,
    this.onStatus,
    this.redactText,
    Map<String, String>? liveText,
  }) : _liveText = liveText ?? {};

  String _identity(String text) => sha256.convert(utf8.encode(text)).toString();
  Directory get directory => Directory(p.join(session.path, 'control'));
  List<Json> get rows =>
      journal?.rows.toList() ?? Session.history(session).toList();
  Json _receipt(Json row) => jsonDecode(jsonEncode(row)) as Json;

  Json? received(List<Json> events, Json input) {
    final existing = events
        .where(
          (e) =>
              e['type'] == 'inputReceived' &&
              e['requestId'] == input['requestId'],
        )
        .lastOrNull;
    if (existing == null &&
        events.any(
          (e) =>
              (e['type'] == 'runStarted' || e['type'] == 'runResumed') &&
              e['requestId'] == input['requestId'],
        )) {
      throw const FormatException('Request id already belongs to a turn');
    }
    if (existing != null) {
      for (final key in [
        'kind',
        'text',
        'source',
        'visibility',
        'pin',
        'interrupt',
      ]) {
        final same = key == 'text' && existing['inputTextSha256'] is String
            ? input[key] is String &&
                  existing['inputTextSha256'] == _identity(input[key])
            : existing[key] == input[key];
        if (!same)
          throw FormatException('Request id reused with different input');
      }
    }
    return existing == null ? null : _receipt(existing);
  }

  /// Revalidate a queue snapshot under the same lease that starts the run.
  void verifyPending(
    Json receipt,
    String text, {
    required bool resume,
    required bool hasAttachments,
  }) {
    if (resume ||
        receipt['kind'] == 'context' ||
        rows.any(
          (row) =>
              row['inputId'] == receipt['inputId'] &&
              const {
                'inputApplied',
                'inputDiscarded',
                'runStarted',
              }.contains(row['type']),
        )) {
      throw StateError('Input is not pending');
    }
    if (hasAttachments || liveText(receipt) != text) {
      throw const FormatException('Request id reused with different input');
    }
  }

  Json record(SessionJournal writer, Json input, String? turn) {
    if (input['text'] is! String ||
        input['requestId'] is! String ||
        !const {'steer', 'queue', 'context'}.contains(input['kind'])) {
      throw const FormatException('Invalid input receipt');
    }
    final existing = received(writer.rows, input);
    if (existing != null) return existing;
    final text = input['text'] as String;
    if (utf8.encode(text).length > 65536)
      throw FormatException('Input too large (limit 65536 bytes)');
    final id = newId();
    final candidate = redactText?.call(text) ?? text;
    final evidence = isCredentialText(candidate)
        ? redactedCredential
        : candidate;
    final protected = evidence != text || isCredentialText(text);
    if (turn == null && protected) {
      throw const FormatException(
        'Protected input requires an active session receiver',
      );
    }
    final fields = {
      for (final key in [
        'kind',
        'requestId',
        'source',
        'visibility',
        'pin',
        'interrupt',
      ])
        if (input.containsKey(key)) key: input[key],
    };
    final row = writer.record({
      ...fields,
      'text': evidence,
      if (protected) 'inputTextSha256': _identity(text),
      'type': 'inputReceived',
      'inputId': id,
      if (turn != null) 'runId': turn,
      'origin': {
        'kind': input['kind'] == 'context' ? 'host' : 'user',
        'client': 'cli',
      },
    });
    if (protected) _liveText[id] = text;
    writer.afterCommit(() => onReceive?.call(_receipt(row)));
    return _receipt(row);
  }

  Future<Json> send(
    Json input, {
    bool Function(String)? requiresLiveReceiver,
    AgentBinding? agent,
  }) async {
    if (utf8.encode(input['text'] as String).length > 65536)
      throw FormatException('Input too large (limit 65536 bytes)');
    List<Json> authorizedRows() {
      final events = rows;
      AgentBinding.verify(events, agent);
      return events;
    }

    final previous = received(authorizedRows(), input);
    if (previous != null) return previous;
    try {
      final writer = await SessionWriter.open(session);
      try {
        AgentBinding.verify(writer.rows, agent);
        if (input['kind'] == 'steer')
          throw StateError('No active turn to steer');
        final retry = received(writer.rows, input);
        if (retry != null) return retry;
        if (requiresLiveReceiver?.call(input['text'] as String) == true) {
          throw const FormatException(
            'Protected input requires an active session receiver',
          );
        }
        return InputPolicy.admitOffline<Json>(
          session,
          writer.rows,
          Platform.environment,
          (credentials) {
            if (credentials.any((input['text'] as String).contains)) {
              throw const FormatException(
                'Protected input requires an active session receiver',
              );
            }
            return record(writer, input, null);
          },
        );
      } finally {
        writer.close();
      }
    } on SessionBusy {
      final turn = authorizedRows()
          .where((r) => r['type'] == 'runStarted')
          .lastOrNull?['runId'];
      final watch = Stopwatch()..start();
      while (true) {
        final result = received(authorizedRows(), input);
        if (result != null) return result;
        if (watch.elapsed > const Duration(seconds: 10) ||
            !SessionWriter.active(session)) {
          throw SessionBusy();
        }
        try {
          await InputChannel.send(_endpoint, {
            ...input,
            if (agent != null) 'agent': agent.identity,
            if (input['kind'] == 'steer' && turn != null) 'target': turn,
          });
        } on Exception {
          // The active writer may still be opening the channel. Even when a
          // response is lost, the journal reconciles a committed receipt.
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  }

  File get _endpoint => File(p.join(directory.path, 'input.endpoint'));

  Future<InputChannel> listen(void Function(Json) receive) =>
      InputChannel.open(_endpoint, receive);

  List<Json> apply(SessionJournal writer, String turn) {
    final history = rows;
    final applied = history
        .where((r) => ['inputApplied', 'inputDiscarded'].contains(r['type']))
        .map((r) => r['inputId'])
        .toSet();
    final messages = <Json>[];
    for (final input in history.where(
      (e) =>
          e['type'] == 'inputReceived' &&
          !applied.contains(e['inputId']) &&
          (e['kind'] == 'steer' && e['runId'] == turn ||
              e['kind'] == 'context' && e['visibility'] != 'host'),
    )) {
      final raw = _liveText.remove(input['inputId']);
      if (raw == null && input['inputTextSha256'] != null) {
        _update(writer, {
          'type': 'inputDiscarded',
          'runId': turn,
          'inputId': input['inputId'],
          'kind': input['kind'],
          'reason': 'protectedInputUnavailable',
          'protectedInput': true,
        });
        continue;
      }
      final row = _update(writer, {
        ...input,
        'type': 'inputApplied',
        'runId': turn,
        'boundary': {'kind': 'beforeModelRequest'},
      });
      messages.add(renderInput(raw == null ? row : {...row, 'text': raw}));
    }
    return messages;
  }

  void discardForTurn(
    SessionJournal writer,
    String turn,
    String reason, {
    bool keepFollowUps = false,
  }) {
    final history = rows;
    final consumed = history
        .where(
          (e) => [
            'runStarted',
            'inputApplied',
            'inputDiscarded',
          ].contains(e['type']),
        )
        .map((e) => e['inputId'])
        .toSet();
    for (final input in history.where(
      (e) =>
          e['type'] == 'inputReceived' &&
          !consumed.contains(e['inputId']) &&
          ((!keepFollowUps && e['kind'] == 'queue') ||
              e['kind'] == 'steer' &&
                  e['runId'] == turn &&
                  (!keepFollowUps || e['source'] == terminalSteering)),
    )) {
      _liveText.remove(input['inputId']);
      _update(writer, {
        'type': 'inputDiscarded',
        'runId': turn,
        'inputId': input['inputId'],
        'kind': input['kind'],
        if (input['source'] != null) 'source': input['source'],
        'reason': reason,
        if (input['inputTextSha256'] != null) 'protectedInput': true,
      });
    }
  }

  Json _update(SessionJournal writer, Json data) {
    final row = writer.record(data);
    writer.afterCommit(() => onStatus?.call(_receipt(row)));
    return row;
  }

  Future<Json> discard(String inputId, String request) async {
    final writer = await SessionWriter.open(session);
    try {
      AgentBinding.verify(writer.rows, null);
      return discardFrom(writer, inputId, request);
    } finally {
      writer.close();
    }
  }

  static Json discardFrom(
    SessionJournal writer,
    String inputId,
    String request,
  ) {
    final history = writer.rows;
    final prior = history
        .where((e) => e['type'] == 'inputDiscarded' && e['inputId'] == inputId)
        .lastOrNull;
    if (prior != null) return prior;
    if (!history.any(
          (e) => e['type'] == 'inputReceived' && e['inputId'] == inputId,
        ) ||
        history.any(
          (e) =>
              ['inputApplied', 'runStarted'].contains(e['type']) &&
              e['inputId'] == inputId,
        ))
      throw StateError('Input is not pending');
    return writer.record({
      'type': 'inputDiscarded',
      'inputId': inputId,
      'reason': 'user',
      'requestId': request,
    });
  }

  /// Includes protected follow-ups whose original text is no longer in memory.
  static bool hasPendingFollowUps(List<Json> history) => _pending(
    history,
  ).any((e) => e['kind'] == 'queue' || e['kind'] == 'steer');

  static Iterable<Json> _pending(List<Json> history) {
    final consumed = history
        .where(
          (e) => [
            'runStarted',
            'inputDiscarded',
            'inputApplied',
          ].contains(e['type']),
        )
        .map((e) => e['inputId'])
        .toSet();
    final requests = history
        .where((e) => e['type'] == 'runStarted')
        .map((e) => e['requestId'])
        .toSet();
    return history.where(
      (e) =>
          e['type'] == 'inputReceived' &&
          !consumed.contains(e['inputId']) &&
          !requests.contains(e['requestId']),
    );
  }

  void discardUnavailableFollowUps(SessionJournal writer) {
    for (final row in _pending(rows).where(
      (e) =>
          (e['kind'] == 'queue' || e['kind'] == 'steer') &&
          e['inputTextSha256'] != null &&
          !_liveText.containsKey(e['inputId']),
    )) {
      _update(writer, {
        'type': 'inputDiscarded',
        'runId': row['runId'],
        'inputId': row['inputId'],
        'kind': row['kind'],
        if (row['source'] != null) 'source': row['source'],
        'reason': 'protectedInputUnavailable',
        'protectedInput': true,
      });
    }
  }

  Json? get queued => queuedFrom(rows);
  Json? queuedFrom(List<Json> history) {
    final pending = _pending(history).where(
      (e) =>
          e['inputTextSha256'] == null || _liveText.containsKey(e['inputId']),
    );
    return pending.where((e) => e['kind'] == 'steer').firstOrNull ??
        pending.where((e) => e['kind'] == 'queue').firstOrNull;
  }

  String liveText(Json receipt) =>
      _liveText[receipt['inputId']] ??
      (receipt['inputTextSha256'] == null
          ? receipt['text'] as String
          : throw StateError('Protected input is unavailable'));

  void consume(Json receipt) => _liveText.remove(receipt['inputId']);
}

Json renderInput(Json e) => {
  'role': 'user',
  'origin': e['kind'],
  'text': e['kind'] == 'context'
      ? '[Host context from ${e['source']}]\n${e['text']}'
      : e['text'],
};
