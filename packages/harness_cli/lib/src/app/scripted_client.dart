import 'dart:convert';
import 'package:flutter_agent_harness/credential_redaction.dart';
import 'package:flutter_agent_harness/model.dart';
import 'package:flutter_agent_harness/runtime.dart';

final _mcpCall = RegExp(r'^mcp\s+call\s+\S+\s+\S+\s+');
final _jsonPayload = RegExp(r'^[{\["]');
const _invalidPayload = '[invalid JSON payload omitted]';

bool _looksLikeJson(String payload) =>
    _jsonPayload.hasMatch(payload.trimLeft());

/// Redact parsed scripted tool input, including rejected payload shapes.
/// A malformed JSON payload contributes only a diagnostic to evidence.
String redactScriptedMcpInput(
  String message,
  void Function(String) found,
  bool Function(String) known, {
  bool Function(Object?)? knownScalar,
}) {
  final call = _mcpCall.firstMatch(message);
  if (call == null) return message;
  final raw = message.substring(call.end);
  final Object? payload;
  try {
    payload = jsonDecode(raw);
  } on FormatException {
    return _looksLikeJson(raw)
        ? message.substring(0, call.end) + _invalidPayload
        : message;
  }
  final masked = redactCredentialPayload(
    payload,
    known: known,
    knownScalar: knownScalar,
    found: found,
  );
  final serialized = jsonEncode(masked);
  return serialized == jsonEncode(payload)
      ? message
      : message.substring(0, call.end) + serialized;
}

class ScriptedClient implements ModelClient, StreamingMode {
  final Future<void> Function()? gate;
  ScriptedClient({this.gate});
  @override
  String get adapter => 'scripted';
  @override
  bool get streaming => true;
  final failed = <Object?>{};
  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    final index = history.lastIndexWhere(
      (r) => r['role'] == 'user' && r['origin'] == null,
    );
    final message =
        history[index < 0 ? history.length - 1 : index]['text'] as String;
    final words = message.split(RegExp(r'\s+'));
    final results = history.skip(index + 1).where((r) => r['role'] == 'tool');
    final result = results.lastOrNull?['result'];
    final modifiedPath = result?['hookModifiedArguments']?['path'];
    String? tool;
    Json args = {};
    var emittedChunks = false;
    var answer = 'You said: $message';
    final command = _mcpCall.firstMatch(message);
    if (command != null) {
      final raw = message.substring(command.end);
      if (_looksLikeJson(raw)) {
        try {
          jsonDecode(raw);
        } on FormatException {
          yield TextDelta('Expected a JSON object.');
          yield AttemptCompleted('endTurn', 'answer');
          return;
        }
      }
    }
    if (history.last['origin'] == 'compaction') {
      answer = jsonEncode({
        'goal': 'Continue the task',
        'progress': ['Earlier results are recorded.'],
        'decisions': [],
        'files': [],
        'openItems': [],
        'notes': 'Use recorded evidence.',
      });
    } else {
      switch (words.first) {
        case 'stream' when words.length >= 2 && int.tryParse(words[1]) != null:
          final n = int.parse(words[1]);
          final emitted = StringBuffer();
          emittedChunks = true;
          for (var i = 1; i <= n; i++) {
            if (cancel.cancelled) return;
            final chunk = 'chunk $i${i < n ? ' ' : ''}';
            yield TextDelta(chunk);
            emitted.write(chunk);
            if (gate != null || words.last == 'slow')
              await Future.any([
                cancel.signal,
                gate?.call() ??
                    Future<void>.delayed(const Duration(milliseconds: 50)),
              ]);
          }
          answer = emitted.toString();
        case 'remember':
          answer = 'OK';
        case 'recall' when words.length > 1:
          final query = words.skip(1).join(' ');
          final prior = history
              .take(index)
              .where(
                (r) =>
                    r['role'] == 'user' &&
                    r['origin'] == null &&
                    r['text'].toString().contains(query),
              )
              .lastOrNull;
          answer = prior == null
              ? 'I do not remember $query'
              : 'Earlier you said: ${prior['text']}';
        case 'edit' || 'read' || 'bulk' when words.length >= 2:
          if (results.isEmpty ||
              words.first == 'bulk' &&
                  results.length < (int.tryParse(words.last) ?? 1)) {
            tool = 'read_file';
            args = {'path': words[1]};
          } else if (words.first == 'edit' &&
              words.length >= 4 &&
              results.length == 1 &&
              result['version'] != null) {
            tool = 'edit_file';
            args = {
              'path': words[1],
              'oldText': words[2],
              'newText': words.skip(3).join(' '),
              'expectedVersion': result['version'],
            };
          } else {
            answer = switch (words.first) {
              'bulk' => 'Read ${results.length} times',
              'edit' =>
                result['status'] == 'ok'
                    ? 'Edited ${modifiedPath ?? words[1]}'
                    : '${result['status']}',
              _ => '${result['content'] ?? result['status']}'.split('\n').first,
            };
          }
        case 'write' when words.length >= 3:
          if (result == null) {
            tool = 'write_file';
            args = {'path': words[1], 'content': words.skip(2).join(' ')};
          } else {
            answer = result['status'] == 'ok'
                ? 'Wrote ${modifiedPath ?? words[1]}'
                : '${result['status']}';
          }
        case 'run' when words.length >= 2:
          if (result == null) {
            tool = 'run_command';
            args = {'executable': words[1], 'args': words.skip(2).toList()};
          } else {
            answer = result['status'] == 'ok'
                ? 'exit ${result['exitCode']}: ${result['stdout'].toString().trimRight().split('\n').last}'
                : '${result['status']}';
          }
        case 'shell' || 'shell-bg'
            when words.length >= 2 && schemas.containsKey('run_shell'):
          if (result == null) {
            tool = 'run_shell';
            args = {
              'command': message.substring(words.first.length).trimLeft(),
              if (words.first == 'shell-bg') 'background': true,
            };
          } else {
            answer = jsonEncode(result);
          }
        case 'jobs' when schemas.containsKey('job_list'):
          if (result == null) {
            tool = 'job_list';
          } else {
            answer = jsonEncode(result);
          }
        case 'job-status' || 'job-cancel':
          final name = words.first == 'job-status'
              ? 'job_status'
              : 'job_cancel';
          if (result != null) {
            answer = jsonEncode(result);
          } else if (schemas.containsKey(name)) {
            final id =
                words.elementAtOrNull(1) ??
                history
                    .take(index)
                    .map((row) => row['result'])
                    .whereType<Json>()
                    .where(
                      (row) =>
                          row['status'] == 'running' && row['jobId'] is String,
                    )
                    .lastOrNull?['jobId'];
            if (id is String) {
              tool = name;
              args = {'jobId': id};
            }
          }
        case 'capabilities' when schemas.containsKey('capability_discover'):
          if (result == null) {
            tool = 'capability_discover';
          } else {
            answer = jsonEncode(result);
          }
        case 'skill'
            when words.length >= 2 && schemas.containsKey('skill_activate'):
          if (result == null) {
            tool = 'skill_activate';
            args = {'id': 'skills:${words[1]}'};
          } else if (results.length == 1 &&
              result['status'] == 'ok' &&
              words.length >= 5 &&
              words[2] == 'write') {
            tool = 'read_file';
            args = {'path': words[3]};
          } else if (results.length == 2 &&
              result['version'] is String &&
              words.length >= 5 &&
              words[2] == 'write') {
            tool = 'write_file';
            args = {
              'path': words[3],
              'content': words.skip(4).join(' '),
              'expectedVersion': result['version'],
            };
          } else {
            answer = jsonEncode(result);
          }
        case 'mcp'
            when words.length >= 3 && schemas.containsKey('mcp_discover'):
          final source = 'mcp:${words[2]}';
          if (words[1] == 'list' && result == null) {
            tool = 'mcp_discover';
            args = {'id': source};
          } else if (words[1] == 'call' &&
              words.length >= 5 &&
              result == null) {
            final id = '$source:${words[3]}';
            final descriptor = history
                .take(index)
                .where(
                  (row) =>
                      row['role'] == 'tool' && row['name'] == 'mcp_discover',
                )
                .expand(
                  (row) =>
                      (row['result']?['tools'] as List?)?.cast<Json>() ??
                      const <Json>[],
                )
                .where((row) => row['id'] == id)
                .lastOrNull;
            if (descriptor == null) {
              answer = 'Run mcp list ${words[2]} first.';
            } else {
              try {
                final arguments = jsonDecode(
                  message.substring(_mcpCall.firstMatch(message)!.end),
                );
                if (arguments is! Json) throw const FormatException();
                tool = 'mcp_invoke';
                args = {
                  'id': id,
                  'revision': descriptor['revision'],
                  'arguments': arguments,
                };
              } on FormatException {
                answer = 'Expected a JSON object.';
              }
            }
          } else if (result != null) {
            answer = jsonEncode(result);
          }
        case 'ask' when words.length > 1:
          final parts = message.substring(4).split('|');
          final labels = parts.length > 1
              ? parts.last.split(',').map((s) => s.trim()).toList()
              : <String>[];
          final choices = [
            for (final (i, label) in labels.indexed)
              {'id': String.fromCharCode(97 + i), 'label': label},
          ];
          if (result == null) {
            tool = 'ask_user';
            args = {'question': parts.first.trim(), 'options': choices};
          } else if (result['text'] != null) {
            answer = 'Hello, ${result['text']}';
          } else if (result['status'] == 'answered') {
            answer =
                'You chose ${choices.firstWhere((o) => o['id'] == result['choiceIds'][0])['label']}';
          } else {
            answer = 'No answer given';
          }
        case 'fail' when words.length > 1:
          if (failed.add(history[index]['sourceSequence']))
            throw ModelError(words[1]);
          answer = 'Recovered';
      }
    }
    if (tool != null) {
      yield CallFragment(0, jsonEncode(args), name: tool, id: newId());
    } else if (!emittedChunks) {
      yield TextDelta(answer);
    }
    yield UsageReported({
      'inputTokens': jsonEncode(history).length ~/ 4,
      'outputTokens': (tool == null ? answer : jsonEncode(args)).length ~/ 4,
    });
    yield AttemptCompleted(
      tool == null ? 'endTurn' : 'toolUse',
      tool == null ? 'answer' : 'call',
    );
  }
}

/// The offline demo model. It says plainly that it is a demo instead of
/// echoing the message. The terminal UI plays richer demo flows itself.
class DemoClient implements ModelClient, StreamingMode {
  final bool zh;
  DemoClient(this.zh);
  @override
  String get adapter => 'scripted';
  @override
  bool get streaming => true;
  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    final answer = zh
        ? '这是演示模式，回复是预设的，不会调用任何模型，也不会改动你的文件。\n\n'
              '真实模型会读取项目文件、运行命令、在改动前请你确认，然后用几句话说明结果。\n'
              '连接真实模型：退出后运行 `harness init`（约 30 秒）。'
        : 'This is demo mode. Replies are pre-written; no model is called and '
              'no files are changed.\n\nA real model reads your project, runs '
              'commands, asks before changing files, and then explains the '
              'result.\nConnect a real model: exit and run `harness init` '
              '(about 30 seconds).';
    yield TextDelta(answer);
    yield UsageReported({'inputTokens': 0, 'outputTokens': 0});
    yield AttemptCompleted('endTurn', 'answer');
  }
}
