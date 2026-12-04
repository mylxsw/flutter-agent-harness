import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'runtime.dart';
import 'session.dart';
import 'transcript.dart';
import 'workspace.dart';

class UnknownEffect implements Exception {
  final String session, call;
  UnknownEffect(this.session, this.call);
  @override
  String toString() =>
      'Unresolved effect $call blocks session $session; run resolve';
}

class TurnOutcome {
  final String status, turnId;
  final int code;
  final String? answer;
  final bool duplicate;
  TurnOutcome(
    this.turnId,
    this.status,
    this.code, {
    this.answer,
    this.duplicate = false,
  });
}

class DurableSession {
  final Directory directory;
  final SessionStore? store;
  final Directory? suppliedWorkspace;
  DurableSession(this.directory, {this.store, this.suppliedWorkspace});
  Transcript get transcript => Transcript.fold(Session.history(directory));
  Workspace files(Transcript state) {
    final path = state.workspace,
        supplied = suppliedWorkspace?.resolveSymbolicLinksSync();
    if (path != null && supplied != null && path != supplied)
      throw FormatException('Workspace differs from recorded path');
    if (path == null && supplied == null)
      throw FormatException('Supply --workspace to attach the legacy session');
    final workspace = Workspace(Directory(path ?? supplied!));
    final journal = directory.resolveSymbolicLinksSync();
    if (workspace.root == journal || p.isWithin(workspace.root, journal))
      throw FormatException('Keep the session outside the workspace');
    return workspace;
  }

  TurnOutcome? duplicate(
    Transcript state,
    String request,
    String task, {
    required bool active,
  }) {
    final run = state.requests[request];
    if (run == null) return null;
    if (run['message'] != task)
      throw FormatException('Request id $request was used for different input');
    final id = run['runId'] as String;
    final finish = state.finishes[id];
    final status = finish?['status'] ?? (active ? 'active' : 'interrupted');
    return TurnOutcome(
      id,
      status,
      _code(state, id, status),
      answer: finish?['answer'],
      duplicate: true,
    );
  }

  int _code(Transcript state, String id, String status) {
    if (status == 'active') return 6;
    if (status == 'cancelled') return 3;
    if (status != 'completed') return 1;
    for (final event in state.events.where(
      (e) => e['runId'] == id && e['type'] == 'toolFinished',
    )) {
      switch (event['result']['status']) {
        case 'denied':
          return 2;
        case 'conflict':
          return 4;
        case 'rejected' || 'unavailable':
          return 1;
      }
    }
    return 0;
  }

  void guard(Transcript state, Workspace workspace) {
    void check(Transcript s) {
      if (s.unresolved.isNotEmpty) {
        final e = s.unresolved.first;
        throw UnknownEffect(e['sessionId'], e['toolCallId']);
      }
    }

    check(state);
    for (final dir in store?.list() ?? <Directory>[]) {
      if (dir.path == directory.path) continue;
      final sibling = Transcript.fold(Session.history(dir));
      if (sibling.workspace == workspace.root) check(sibling);
    }
  }

  Directory get controls => Directory('${directory.path}/control');
  String? cancel(String request) {
    final state = transcript;
    for (final e in state.events.where(
      (e) => e['type'] == 'cancelRequested' && e['requestId'] == request,
    )) {
      return e['runId'];
    }
    final turn = state.unfinished.lastOrNull?['runId'];
    if (turn == null || !SessionWriter.active(directory)) return null;
    controls.createSync();
    final key = sha256.convert(utf8.encode(request));
    final file = File('${controls.path}/cancel-$turn-$key.json');
    final tmp = File('${controls.path}/${newId()}.tmp');
    tmp.writeAsStringSync(jsonEncode(request), flush: true);
    try {
      if (!file.existsSync()) tmp.renameSync(file.path);
    } finally {
      if (tmp.existsSync()) tmp.deleteSync();
    }
    return turn;
  }

  Future<TurnOutcome> submit(
    String request,
    String task,
    Model model,
    Future<bool> Function(Json) approve, {
    Cancellation? cancel,
    void Function(Json)? onEvent,
    void Function(Json)? afterEffect,
  }) async {
    final previous = duplicate(
      transcript,
      request,
      task,
      active: SessionWriter.active(directory),
    );
    if (previous != null) return previous;
    files(transcript);
    late SessionWriter writer;
    try {
      writer = await SessionWriter.open(directory);
    } on SessionBusy {
      final result = duplicate(transcript, request, task, active: true);
      if (result != null) return result;
      rethrow;
    }
    final turn = newId(), token = cancel ?? Cancellation();
    Timer? timer;
    var active = false;
    final seen = <String>{};
    void recordCancel(String id) {
      if (!active || !seen.add(id)) return;
      writer.record({
        'type': 'cancelRequested',
        'runId': turn,
        'turnId': turn,
        'requestId': id,
      });
      token.cancel();
    }

    void poll() {
      if (!controls.existsSync()) return;
      for (final f in controls.listSync().whereType<File>()) {
        if (p.basename(f.path).startsWith('cancel-$turn-')) {
          recordCancel(jsonDecode(f.readAsStringSync()) as String);
          f.deleteSync();
        }
      }
    }

    try {
      var state = transcript;
      final prior = duplicate(state, request, task, active: false);
      if (prior != null) return prior;
      final workspace = files(state);
      guard(state, workspace);
      if (state.workspace == null)
        writer.record({'type': 'sessionAttached', 'workspace': workspace.root});
      for (final event in state.recoveryRecords()) writer.record(event);
      state = transcript;
      active = true;
      token.signal.then((_) {
        if (active && seen.isEmpty) recordCancel(newId());
      });
      timer = Timer.periodic(const Duration(milliseconds: 100), (_) => poll());
      final status = await Run(
        log: writer,
        model: model,
        history: state.modelHistory(),
        requestId: request,
        tools: workspace.tools(writable: true),
        approve: (proposal) async {
          final decision = await approve(proposal);
          if (active) poll();
          return decision;
        },
        cancellation: token,
        observe: onEvent,
        beforeEffect: (_) => poll(),
        afterEffect: afterEffect,
      ).execute(task, runId: turn);
      final end = transcript;
      return TurnOutcome(
        turn,
        status,
        _code(end, turn, status),
        answer: end.finishes[turn]?['answer'],
      );
    } finally {
      active = false;
      timer?.cancel();
      try {
        if (controls.existsSync()) {
          for (final f in controls.listSync()) {
            if (p.basename(f.path).startsWith('cancel-$turn-')) f.deleteSync();
          }
        }
      } finally {
        writer.close();
      }
    }
  }

  Json observation(Json call, Workspace workspace) {
    final args = call['arguments'];
    final expected = args['expectedVersion'] ?? 'absent',
        proposed = sha256.convert(utf8.encode(args['content'])).toString(),
        observed = workspace.observe(args['path']);
    return {
      'expectedVersion': expected,
      'proposedVersion': proposed,
      'observedVersion': observed,
      'outcome': observed == proposed
          ? 'applied'
          : observed == expected
          ? 'notApplied'
          : 'diverged',
    };
  }

  Future<Json> reconcile(String callId, String request) async {
    final writer = await SessionWriter.open(directory);
    try {
      final state = transcript;
      final call = state.calls[callId];
      if (call?['type'] == 'toolReconciled') return call!;
      if (call == null || !state.unresolved.contains(call))
        throw StateError('No unresolved write with that ID');
      final workspace = files(state);
      final evidence = observation(call, workspace);
      if (state.workspace == null)
        writer.record({'type': 'sessionAttached', 'workspace': workspace.root});
      final result = {
        ...call,
        ...evidence,
        'type': 'toolReconciled',
        'requestId': request,
        'result': {
          'status': 'unknown',
          'reconciliation': evidence['outcome'],
          'version': evidence['observedVersion'],
        },
      };
      final recorded = writer.record(result);
      final updated = transcript;
      if (updated.unresolved.isEmpty) {
        for (final e in updated.recoveryRecords()) writer.record(e);
      }
      return recorded;
    } finally {
      writer.close();
    }
  }
}
