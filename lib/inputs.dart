import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'runtime.dart';
import 'session.dart';

class InputInbox {
  static const terminalSteering = 'terminal-steering';

  final Directory session;
  final void Function(Json)? onReceive, onStatus;
  InputInbox(this.session, {this.onReceive, this.onStatus});
  Directory get directory => Directory(p.join(session.path, 'control'));
  List<Json> get rows => Session.history(session).toList();
  Json? received(List<Json> events, Json input) {
    final existing = events
        .where(
          (e) =>
              e['type'] == 'inputReceived' &&
              e['requestId'] == input['requestId'],
        )
        .lastOrNull;
    if (existing != null) {
      for (final key in [
        'kind',
        'text',
        'source',
        'visibility',
        'pin',
        'interrupt',
      ]) {
        if (existing[key] != input[key])
          throw FormatException('Request id reused with different input');
      }
    }
    return existing;
  }

  Json record(SessionWriter writer, Json input, String? turn) {
    final existing = received(rows, input);
    if (existing != null) return existing;
    final row = writer.record({
      ...input,
      'type': 'inputReceived',
      'inputId': newId(),
      if (turn != null) 'runId': turn,
      'origin': {
        'kind': input['kind'] == 'context' ? 'host' : 'user',
        'client': 'cli',
      },
    });
    onReceive?.call(row);
    return row;
  }

  Future<Json> send(Json input) async {
    if (utf8.encode(input['text'] as String).length > 65536)
      throw FormatException('Input too large (limit 65536 bytes)');
    final previous = received(rows, input);
    if (previous != null) return previous;
    try {
      final writer = await SessionWriter.open(session);
      try {
        if (input['kind'] == 'steer')
          throw StateError('No active turn to steer');
        return record(writer, input, null);
      } finally {
        writer.close();
      }
    } on SessionBusy {
      final turn = rows
          .where((r) => r['type'] == 'runStarted')
          .lastOrNull?['runId'];
      directory.createSync();
      final name = newId();
      final draft = File(p.join(directory.path, '$name.tmp'));
      draft.writeAsStringSync(
        jsonEncode({...input, if (input['kind'] == 'steer') 'target': turn}),
        flush: true,
      );
      final file = draft.renameSync(p.join(directory.path, 'input-$name.json'));
      final watch = Stopwatch()..start();
      while (true) {
        final result = received(rows, input);
        if (result != null) return result;
        if (watch.elapsed > const Duration(seconds: 10) ||
            !SessionWriter.active(session)) {
          try {
            file.renameSync('${file.path}.withdrawn').deleteSync();
          } on FileSystemException {
            if (received(rows, input) != null) continue;
          }
          throw SessionBusy();
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  }

  void poll(SessionWriter writer, String turn) {
    if (!directory.existsSync()) return;
    for (final file in directory.listSync().whereType<File>()) {
      final name = p.basename(file.path);
      if (!name.startsWith('input-') || !name.endsWith('.json')) continue;
      late File claimed;
      try {
        claimed = file.renameSync('${file.path}.claimed');
      } on FileSystemException {
        continue;
      }
      try {
        final input = jsonDecode(claimed.readAsStringSync()) as Json;
        if (input['target'] == null || input['target'] == turn)
          record(writer, input, turn);
      } on FormatException {
        /* A conflicting receipt remains available to the sender. */
      } finally {
        claimed.deleteSync();
      }
    }
  }

  List<Json> apply(SessionWriter writer, String turn) {
    poll(writer, turn);
    final history = rows;
    final applied = history
        .where((r) => ['inputApplied', 'inputDiscarded'].contains(r['type']))
        .map((r) => r['inputId'])
        .toSet();
    return [
      for (final input in history.where(
        (e) =>
            e['type'] == 'inputReceived' &&
            !applied.contains(e['inputId']) &&
            (e['kind'] == 'steer' && e['runId'] == turn ||
                e['kind'] == 'context' && e['visibility'] != 'host'),
      ))
        renderInput(
          _update(writer, {
            ...input,
            'type': 'inputApplied',
            'runId': turn,
            'boundary': {'kind': 'beforeModelRequest'},
          }),
        ),
    ];
  }

  void discardForTurn(
    SessionWriter writer,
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
      _update(writer, {
        'type': 'inputDiscarded',
        'runId': turn,
        'inputId': input['inputId'],
        'kind': input['kind'],
        if (input['source'] != null) 'source': input['source'],
        'reason': reason,
      });
    }
  }

  Json _update(SessionWriter writer, Json data) {
    final row = writer.record(data);
    onStatus?.call(row);
    return row;
  }

  Future<Json> discard(String inputId, String request) async {
    final writer = await SessionWriter.open(session);
    try {
      final history = rows;
      final prior = history
          .where(
            (e) => e['type'] == 'inputDiscarded' && e['inputId'] == inputId,
          )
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
    } finally {
      writer.close();
    }
  }

  Json? get queued {
    final history = rows;
    final requests = history
        .where((r) => r['type'] == 'runStarted')
        .map((r) => r['requestId'])
        .toSet();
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
    final pending = history.where(
      (e) =>
          e['type'] == 'inputReceived' &&
          !consumed.contains(e['inputId']) &&
          !requests.contains(e['requestId']),
    );
    final promoted = pending.where((e) => e['kind'] == 'steer').firstOrNull;
    if (promoted != null) return promoted;
    return pending
        .where(
          (e) =>
              e['type'] == 'inputReceived' &&
              e['kind'] == 'queue' &&
              !requests.contains(e['requestId']),
        )
        .firstOrNull;
  }
}

Json renderInput(Json e) => {
  'role': 'user',
  'origin': e['kind'],
  'text': e['kind'] == 'context'
      ? '[Host context from ${e['source']}]\n${e['text']}'
      : e['text'],
};
