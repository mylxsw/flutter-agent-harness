import 'dart:convert';

import 'package:flutter_agent_harness/credential_redaction.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:path/path.dart' as p;

import '../app/controller.dart';
import '../app/interactions.dart';
import 'rpc.dart';

final class AcpAgentView implements AgentView {
  AcpAgentView(this.controller, this.rpc, this.diagnostic);

  final AgentController controller;
  final AcpRpc rpc;
  final void Function(String) diagnostic;
  String get sessionId => p.basename(controller.session!.directory.path);
  Cancellation? _turn;
  final _calls = <String, String>{};
  final _permissions = <String, Cancellation>{};
  final _credentials = <String>{};
  bool _streamed = false;
  StreamRedactor? _stream;

  StreamRedactor _streamRedactor() => StreamRedactor({
    ...controller.config.secrets,
    ...controller.capabilities.secrets,
    ..._credentials,
  });

  void start(Cancellation turn) => _turn = turn;

  bool _known(String text) =>
      controller.redactApprovalValue(text) != text ||
      _credentials.any(text.contains);

  String redact(String text) => isCredentialText(text) || _known(text)
      ? redactedCredential
      : controller.config.redact(text);

  Object? _payload(Object? value) => redactCredentialPayload(
    value,
    known: _known,
    knownScalar: (value) =>
        controller.isApprovalCredentialScalar(value) ||
        matchesCredentialScalar(value, _credentials),
    found: _credentials.add,
  );

  void update(String tag, Json fields) => rpc.notify('session/update', {
    'sessionId': sessionId,
    'update': {'sessionUpdate': tag, ...fields},
  });

  Json _text(String text) => {'type': 'text', 'text': redact(text)};

  void _message(String tag, String text) {
    if (text.isNotEmpty) update(tag, {'content': _text(text)});
  }

  @override
  void delta(String text) {
    if (text.isEmpty) return;
    _streamed = true;
    _message('agent_message_chunk', (_stream ??= _streamRedactor()).add(text));
  }

  @override
  void nonStreamedAnswer(String text) {
    if (!_streamed) _message('agent_message_chunk', text);
  }

  @override
  void event(Json event) {
    switch (event['type']) {
      case 'runStarted':
        if (Session.messageAt(event) case final text?) {
          _message('user_message_chunk', text);
        }
      case 'modelRequested' || 'modelAttemptFailed' || 'modelAttemptAborted':
        _streamed = false;
        _stream = null;
      case 'modelResponded':
        finishStream();
        if (Session.messageAt(event) case final String text
            when event['kind'] == 'call') {
          nonStreamedAnswer(text);
        }
      case 'thoughtDelta':
        if (event['text'] case final String text) {
          _message('agent_thought_chunk', text);
        }
      case 'toolProposed' ||
          'toolStarted' ||
          'toolFinished' ||
          'toolReconciled':
        _toolEvent(event);
    }
  }

  void replay(Iterable<Json> events) {
    for (final row in events) {
      final text = Session.messageAt(row);
      if (text != null) {
        final user =
            row['type'] == 'runStarted' || row['type'] == 'inputApplied';
        _message(user ? 'user_message_chunk' : 'agent_message_chunk', text);
      } else {
        event(row);
      }
    }
    _calls.clear();
  }

  Json _tool(Json event, String id, String status) {
    final name = event['name'] as String? ?? 'Tool';
    final input = _payload(event['arguments']);
    final path = switch (input) {
      {'path': final String path} when !path.contains(redactedCredential) =>
        p.normalize(p.join(controller.workspace.path, path)),
      _ => null,
    };
    return {
      'toolCallId': id,
      'title': redact(name.replaceAll('_', ' ')),
      'name': redact(name),
      'kind': switch (name) {
        'read_file' || 'list_files' || 'list_dir' => 'read',
        'write_file' || 'edit_file' => 'edit',
        'delete_file' => 'delete',
        'move_file' || 'rename_file' => 'move',
        'search' ||
        'search_files' ||
        'find_files' ||
        'history_search' => 'search',
        'run_command' || 'run_shell' => 'execute',
        'think' => 'think',
        'fetch' || 'web_fetch' => 'fetch',
        'switch_mode' => 'switch_mode',
        _ => 'other',
      },
      'status': status,
      if (input != null) 'rawInput': input,
      if (path != null)
        'locations': [
          {'path': path},
        ],
    };
  }

  void _toolEvent(Json row) {
    if (row['toolCallId'] case final String id) {
      final result = row['result'];
      final status = switch (row['type']) {
        'toolProposed' => 'pending',
        'toolStarted' => 'in_progress',
        _
            when result is Json &&
                (result['status'] == null ||
                    result['status'] == 'ok' ||
                    result['status'] == 'running') &&
                (result['exitCode'] ?? 0) == 0 =>
          'completed',
        _ => 'failed',
      };
      if (!_calls.containsKey(id)) {
        update(
          'tool_call',
          _tool(row, id, status == 'in_progress' ? status : 'pending'),
        );
        if (status == 'pending' || status == 'in_progress') {
          _calls[id] = status;
          return;
        }
      }
      if (_calls[id] == status) return;
      _calls[id] = status;
      if (result != null) _permissions[id]?.cancel();
      final output = _payload(result);
      update('tool_call_update', {
        'toolCallId': id,
        'status': status,
        if (output != null) ...{
          'rawOutput': output,
          'content': [
            {
              'type': 'content',
              'content': _text(switch (output) {
                {'diff': final String diff} => diff,
                {'reason': final String reason} => reason,
                _ => status == 'completed' ? 'Tool completed.' : 'Tool failed.',
              }),
            },
          ],
        },
      });
    }
  }

  @override
  Future<ApprovalDecision> approve(Json event) async {
    final turn = _turn;
    if (turn == null || turn.cancelled) return const ApprovalDecision('deny');
    final id = event['toolCallId'] as String;
    final tool = _tool(event, id, 'pending');
    if (event['diff'] case final String diff) {
      tool['content'] = [
        {'type': 'content', 'content': _text(diff)},
      ];
    }
    update(_calls.containsKey(id) ? 'tool_call_update' : 'tool_call', tool);
    _calls[id] = 'pending';
    final persistent =
        event['offers'] is List &&
        (event['offers'] as List).contains('workspace');
    final token = Cancellation();
    final detach = turn.onCancel(token.cancel);
    _permissions[id] = token;
    try {
      final result = await rpc.request('session/request_permission', {
        'sessionId': sessionId,
        'toolCall': tool,
        'options': [
          _option('allow_once', 'Allow once'),
          if (persistent) _option('allow_always', 'Always allow'),
          _option('reject_once', 'Reject'),
        ],
      }, token);
      if (token.cancelled) return const ApprovalDecision('deny');
      switch (result?['outcome']) {
        case {'outcome': 'selected', 'optionId': 'allow_once'}:
          return const ApprovalDecision('once');
        case {'outcome': 'selected', 'optionId': 'allow_always'}
            when persistent:
          return const ApprovalDecision('workspace');
        case {'outcome': 'selected', 'optionId': 'reject_once'}:
          return const ApprovalDecision('deny');
        default:
          turn.cancel();
          return const ApprovalDecision('deny');
      }
    } finally {
      detach();
      _permissions.remove(id);
    }
  }

  Json _option(String id, String name) => {
    'optionId': id,
    'name': name,
    'kind': id,
  };

  @override
  void notice(String message) => diagnostic(redact(message));

  @override
  void info(String title, Json fields) =>
      notice('$title ${jsonEncode(_payload(fields))}');

  @override
  void turnEnded() {
    for (final permission in _permissions.values) {
      permission.cancel();
    }
    for (final entry in _calls.entries) {
      if (entry.value == 'pending' || entry.value == 'in_progress') {
        update('tool_call_update', {
          'toolCallId': entry.key,
          'status': 'failed',
        });
      }
    }
    _calls.clear();
    _turn = null;
    _stream = null;
    _streamed = false;
  }

  @override
  Future<Json?> ask(Json question) async => null;
  @override
  void cancelled(int completedSteps) {}
  @override
  void finishStream() {
    if (_stream case final stream?) {
      _message('agent_message_chunk', stream.flush());
      _stream = null;
    }
  }

  @override
  void usageFooter(String message) {}
  @override
  void usageReport(String message) {}
}
