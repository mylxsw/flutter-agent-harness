import 'dart:convert';
import 'dart:io';
import 'package:flutter_agent_harness/openai.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:flutter_agent_harness/workspace.dart';
import 'package:path/path.dart' as p;

const task =
    'Find the word draft, read the matching file, and change draft to ready. Preserve all other text. Report the tool outcome in English.';
Future<Reply> scripted(List<Json> history, Map<String, Tool> tools) async {
  if (history.length == 1) return Reply.call('list_dir', {});
  final previous = history.last;
  final result = previous['result'] as Json;
  switch (previous['name']) {
    case 'list_dir':
      return Reply.call('search_text', {'query': 'draft'});
    case 'search_text':
      return Reply.call('read_file', {'path': result['matches'].first['path']});
    case 'read_file':
      return Reply.call('edit_file', {
        'path': result['path'],
        'expectedVersion': result['version'],
        'content': (result['content'] as String).replaceFirst('draft', 'ready'),
      });
    default:
      return Reply.answer(
        result['status'] == 'ok'
            ? 'Updated the matching file.'
            : 'No change applied (${result['status']}).',
      );
  }
}

void render(Json e) {
  switch (e['type']) {
    case 'approvalRequested':
      print(e['diff']);
      print('Approve this change? [y/N/cancel]');
    case 'approvalDecided':
      print(e['approved'] ? 'Approved' : 'Denied');
    case 'toolProposed':
      print('Call ${e['name']} ${jsonEncode(e['arguments'])}');
    case 'toolFinished':
      print('Result ${e['name']}: ${jsonEncode(e['result'])}');
    case 'runFinished':
      print('${e['status']}: ${e['answer'] ?? e['reason'] ?? ''}');
    default:
      print(e['type']);
  }
}

void replay(Directory dir) {
  print('Replay');
  final pending = <String, Json>{};
  for (final e in Session.history(dir)) {
    render(e);
    final id = e['toolCallId'];
    if (e['type'] == 'approvalRequested' || e['type'] == 'toolStarted')
      pending[id] = e;
    if (e['type'] == 'toolFinished') pending.remove(id);
  }
  for (final e in pending.values) {
    final args = e['arguments'];
    if (e['type'] == 'approvalRequested') {
      print('Interrupted approval: ${args['path']}');
    } else if (['write_file', 'edit_file'].contains(e['name'])) {
      print(
        'Unresolved write: ${args['path']} (expected ${args['expectedVersion'] ?? 'absent'})',
      );
    }
  }
}

Future<void> main(List<String> args) async {
  try {
    final action = args.first;
    final options = <String, String>{};
    for (var i = 1; i < args.length; i++) {
      final key = args[i];
      if (key == '--cancel-at-approval') {
        options[key] = 'true';
        continue;
      }
      if (![
        '--workspace',
        '--session',
        '--decision',
        '--model',
        '--provider',
      ].contains(key))
        throw FormatException('Unknown option $key');
      options[key] = args[++i];
    }
    Directory dir(String key) =>
        Directory(options[key] ?? (throw FormatException('Missing $key')));
    final session = dir('--session');
    if (action == 'replay') {
      replay(session);
      return;
    }
    final workspace = dir('--workspace');
    if (action == 'init') {
      if (workspace.existsSync() || session.existsSync())
        throw FormatException('Choose two unused directories');
      final a = p.normalize(workspace.absolute.path),
          b = p.normalize(session.absolute.path);
      if (a == b || p.isWithin(a, b) || p.isWithin(b, a))
        throw FormatException(
          'Choose separate workspace and session directories',
        );
      workspace.createSync(recursive: true);
      session.createSync(recursive: true);
      File('${workspace.path}/note.txt').writeAsStringSync('Status: draft\n');
      File(
        '${workspace.path}/guide.txt',
      ).writeAsStringSync('Review the status note.\n');
      print('Sample workspace: ${workspace.path}');
      return;
    }
    if (action != 'run') throw FormatException('Expected init, run or replay');
    final decision = options['--decision'] ?? 'prompt';
    if (!['approve', 'deny', 'prompt'].contains(decision))
      throw FormatException('Unknown decision');
    final Model model = switch (options['--model'] ?? 'scripted') {
      'scripted' => scripted,
      'live' when options['--provider'] == 'openai' =>
        OpenAiModel.environment().call,
      _ => throw FormatException(
        'Choose scripted or live with --provider openai',
      ),
    };
    final token = Cancellation();
    var outcome = 0;
    final run = Run(
      log: Session.start(session),
      tools: Workspace(workspace).tools(writable: true),
      model: model,
      cancellation: token,
      observe: (e) {
        render(e);
        if (e['type'] == 'toolFinished') {
          switch (e['result']['status']) {
            case 'denied':
              outcome = 2;
            case 'conflict':
              outcome = 4;
            case 'rejected' || 'unavailable':
              outcome = 1;
          }
        }
      },
      approve: (e) async {
        final answer = options.containsKey('--cancel-at-approval')
            ? 'cancel'
            : decision == 'prompt'
            ? stdin.readLineSync()?.trim().toLowerCase()
            : decision;
        if (answer == 'cancel') token.cancel();
        return ['approve', 'yes', 'y'].contains(answer);
      },
    );
    final status = await run.execute(task);
    exitCode = status == 'cancelled'
        ? 3
        : status == 'completed'
        ? outcome
        : 1;
  } catch (e) {
    stderr.writeln('Error: $e');
    exitCode = 1;
  }
}
