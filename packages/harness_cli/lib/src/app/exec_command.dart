import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/engine.dart' show HarnessEngine;
import 'package:flutter_agent_harness/policy.dart' show parseTier;
import 'package:flutter_agent_harness/sandbox.dart';
import 'package:json_schema/json_schema.dart';
import 'package:path/path.dart' as p;

import 'catalog.dart';
import 'config.dart';
import 'controller.dart';
import 'host.dart';
import 'interactions.dart';
import 'redaction.dart';
import 'workspace_info.dart';

Directory commandWorkspace(Settings config) {
  final workspace = Directory(
    Directory(
      config.paths.absolute(
        config.flags['--workspace'] ?? config.host.cwd.path,
      ),
    ).resolveSymbolicLinksSync(),
  );
  final root = canonicalStorePath(config.store);
  if (p.equals(workspace.path, root) || p.isWithin(workspace.path, root)) {
    throw FormatException(
      'The session store $root is inside the workspace ${workspace.path}. Pass --store DIR.',
    );
  }
  return workspace;
}

int execFailure(
  Terminal terminal,
  Map<String, String> flags,
  int code,
  String message,
) => _ExecView(terminal, json: flags.containsKey('--json')).fail(code, message);

int execArgumentError(Terminal terminal, String message) =>
    _ExecView(terminal, json: true).fail(1, message);

({Directory workspace, ExecOptions execution, JsonSchema? schema})
validateExecOptions(Settings config) {
  final flags = config.flags;
  if (flags.containsKey('--resume') ||
      flags.containsKey('--continue') && flags.containsKey('--session') ||
      flags.containsKey('--profile') && flags.containsKey('--model')) {
    throw const FormatException('Conflicting options. See harness --help.');
  }
  if (flags['--session']?.trim().isEmpty == true) {
    throw const FormatException('Expected a session ID.');
  }
  final mode = switch (flags['--sandbox']) {
    null || 'workspace_write' => SandboxMode.workspaceWrite,
    'read_only' => SandboxMode.readOnly,
    'danger_full_access' => SandboxMode.dangerFullAccess,
    _ => throw const FormatException(
      'Unknown sandbox mode. See harness --help.',
    ),
  };
  final maxTurns = int.tryParse(flags['--max-turns'] ?? '');
  if (flags.containsKey('--max-turns') && (maxTurns == null || maxTurns < 1)) {
    throw const FormatException('--max-turns must be a positive integer.');
  }
  final schemaPath = flags['--schema'];
  final schema = schemaPath == null
      ? null
      : _schema(File(config.paths.absolute(schemaPath)));
  final budgetMicros = _budgetMicros(flags['--budget-usd']);
  final spec = configuredModelSpec(config);
  if (spec == null) throw FormatException(noModelMessage(config.lang));
  final profile = resolveModelSelection(config, Catalog(config), spec);
  parseTier(flags['--tier'] ?? profile['tier']);
  executionPrices(profile, budgetMicros);
  return (
    workspace: commandWorkspace(config),
    execution: (sandbox: mode, maxTurns: maxTurns, budgetMicros: budgetMicros),
    schema: schema,
  );
}

void requireExecPrompt(String prompt) {
  if (prompt.trim().isEmpty) {
    throw const FormatException('Supply a prompt as an argument or on stdin.');
  }
}

typedef ScheduledExecution = ({
  String id,
  int occurrence,
  void Function(String) sessionStarted,
});

Future<int> runExec(
  HarnessHost host,
  Map<String, String> flags,
  List<String> words,
  List<String> images, {
  HarnessEngine? engine,
  ScheduledExecution? schedule,
}) async {
  final terminal = host.terminal;
  final view = _ExecView(terminal, json: flags.containsKey('--json'));
  final cancel = Cancellation();
  final signals = terminal.interrupts.listen((_) => cancel.cancel());
  AgentController? controller;
  var outcomeReceived = false;
  try {
    final config = Settings(host, flags);
    view.redact = config.redact;
    final (:workspace, :execution, :schema) = validateExecOptions(config);
    view.streamAnswer = schema == null;
    final prompt = words.isEmpty
        ? await readExecInput(terminal, cancel)
        : words.join(' ');
    if (cancel.cancelled) return view.fail(3, 'Interrupted.');
    requireExecPrompt(prompt);
    controller =
        AgentController(config, workspace, execution: execution, engine: engine)
          ..view = view
          ..pendingImagePaths = images;
    if (config.upgrade())
      view.notice('Upgraded the configuration to schema 2.\n');
    controller.initialize(banner: false);
    view.responseRedactor = StreamRedactor(config.secrets);
    final session = controller.ensure(
      schedule: schedule == null
          ? null
          : (id: schedule.id, occurrence: schedule.occurrence),
    );
    view.sessionId = p.basename(session.directory.path);
    schedule?.sessionStarted(view.sessionId!);
    view.emit('session_started', {'model': controller.modelName});
    final outcome = await controller.turn(
      prompt,
      cancellation: cancel,
      validateAnswer: schema == null
          ? null
          : (answer) => _validatedOutput(schema, config, answer),
    );
    outcomeReceived = true;
    await controller.close();
    controller = null;
    final transcript = session.transcript;
    final end = transcript.finishes[outcome.turnId];
    final pause = transcript.pause;
    final reason = end?['reason'] ?? pause?['reason'];
    final code = switch (outcome.status) {
      'cancelled' => 3,
      'denied' => 2,
      _ when end?['limit'] != null => 4,
      'paused'
          when reason == 'awaitingApproval' || reason == 'awaitingAnswer' =>
        2,
      'paused' when reason == 'costBudget' || reason == 'tokenBudget' => 4,
      'completed' => 0,
      _ => 1,
    };
    if (code != 0) {
      final detail = end?['detail'];
      final message = code == 3
          ? 'Interrupted.'
          : 'Turn ${outcome.status}: ${reason ?? 'tool or runtime failure'}'
                '${detail is String ? ' ($detail)' : ''}';
      return view.fail(code, message);
    }
    final answer = outcome.answer ?? '';
    if (schema == null) {
      if (!view.emittedDelta) view.delta(answer);
      view.complete(answer);
    } else {
      view.streamAnswer = true;
      view.delta(answer);
      view.complete(jsonDecode(answer));
    }
    return 0;
  } catch (e) {
    if (!outcomeReceived && cancel.cancelled)
      return view.fail(3, 'Interrupted.');
    final message = e is FormatException
        ? e.message
        : e is TypeError
        ? 'Invalid configuration field type.'
        : e.toString();
    return view.fail(1, message);
  } finally {
    try {
      await controller?.close();
    } on Exception {
      view.notice('error: Could not close the session.\n');
    } finally {
      await signals.cancel();
    }
  }
}

int? _budgetMicros(String? value) {
  if (value == null) return null;
  final decimal = RegExp(r'^(\d*)(?:\.(\d{1,6}))?$').firstMatch(value);
  final dollars = decimal?.group(1);
  final fraction = decimal?.group(2);
  final micros = dollars == null || (dollars.isEmpty && fraction == null)
      ? null
      : int.tryParse("$dollars${(fraction ?? '').padRight(6, '0')}");
  if (micros == null || micros < 0) {
    throw const FormatException(
      '--budget-usd must be a nonnegative decimal with up to six fractional digits.',
    );
  }
  return micros;
}

JsonSchema _schema(File file) {
  try {
    return JsonSchema.create(file.readAsStringSync());
  } on Exception {
    throw const FormatException('Could not load a valid JSON Schema.');
  } on ArgumentError {
    throw const FormatException('Could not load a valid JSON Schema.');
  }
}

String _validatedOutput(JsonSchema schema, Settings config, String answer) {
  final Object? value;
  try {
    value = jsonDecode(answer);
  } on FormatException {
    throw const FormatException('Schema validation requires a JSON answer.');
  }
  // Check the canonical form that can be written to stdout and the journal.
  final String output;
  try {
    output = config.redact(jsonEncode(value));
  } on JsonUnsupportedObjectError {
    throw const FormatException(
      'Schema validation requires finite JSON numbers.',
    );
  }
  final bool valid;
  try {
    valid = schema.validate(jsonDecode(output)).isValid;
  } catch (_) {
    throw const FormatException(
      'Could not validate the answer against the JSON Schema.',
    );
  }
  if (!valid)
    throw const FormatException('Answer does not match the JSON Schema.');
  return output;
}

Future<String> readExecInput(Terminal terminal, Cancellation cancel) async {
  final real = terminal is IoTerminal;
  final iterator = StreamIterator(real ? terminal.text : terminal.lines);
  final prompt = StringBuffer();
  final interrupted = cancel.signal.then((_) => false);
  try {
    while (await Future.any([iterator.moveNext(), interrupted])) {
      if (!real && prompt.isNotEmpty) prompt.write('\n');
      prompt.write(iterator.current);
    }
    return prompt.toString();
  } finally {
    await iterator.cancel();
  }
}

final class _ExecView implements AgentView {
  final Terminal terminal;
  final bool json;
  String Function(String) redact = _unchanged;
  StreamRedactor? responseRedactor;
  String? sessionId, turnId;
  bool streamAnswer = true, emittedDelta = false;

  _ExecView(this.terminal, {required this.json});

  static String _unchanged(String text) => text;

  void emit(String type, [Json fields = const {}]) {
    if (!json) return;
    terminal.write(
      '${jsonEncode({'type': type, if (sessionId != null) 'sessionId': sessionId, if (turnId != null) 'turnId': turnId, ...fields})}\n',
    );
  }

  void complete(Object? answer) {
    finishStream();
    if (!json && emittedDelta) terminal.write('\n');
    emit('turn_finished', {
      'status': 'completed',
      'answer': answer,
      'exitCode': 0,
    });
  }

  int fail(int code, String message) {
    final safe = redact(message);
    notice('error: $safe\n');
    emit('error', {'message': safe, 'exitCode': code});
    if (turnId != null) {
      emit('turn_finished', {
        'status': switch (code) {
          2 => 'denied',
          3 => 'cancelled',
          4 => 'limited',
          _ => 'failed',
        },
        'exitCode': code,
      });
    }
    return code;
  }

  @override
  void delta(String text) {
    if (!streamAnswer || text.isEmpty) return;
    _writeDelta(responseRedactor?.add(text) ?? text);
  }

  void _writeDelta(String text) {
    if (text.isEmpty) return;
    emittedDelta = true;
    if (json) {
      emit('assistant_delta', {'text': redact(text)});
    } else {
      terminal.write(redact(text));
    }
  }

  @override
  void event(Json event) {
    final id = event['runId'];
    if (turnId != null && id != turnId) return;
    switch (event['type']) {
      case 'runStarted' || 'runResumed':
        turnId = id as String;
        emit('turn_started');
      case 'toolStarted' || 'toolFinished':
        final started = event['type'] == 'toolStarted';
        final result = event['result'] as Json?;
        final status = result?['status'];
        final exitCode = result?['exitCode'];
        emit(started ? 'tool_started' : 'tool_finished', {
          'toolCallId': event['toolCallId'],
          'name': redact(event['name'] as String),
          if (!started) 'status': status ?? 'ok',
          if (exitCode is int) 'toolExitCode': exitCode,
        });
      case 'modelResponded' || 'modelAttemptFailed' || 'modelAttemptAborted':
        if (event['usage'] case final Json usage) {
          emit('usage', {'attemptId': event['attemptId'], 'usage': usage});
        }
    }
  }

  @override
  void notice(String message) => terminal.writeError(redact(message));
  @override
  void info(String title, Json fields) {}
  @override
  void usageFooter(String message) {}
  @override
  void usageReport(String message) {}
  @override
  void finishStream() => _writeDelta(responseRedactor?.flush() ?? '');
  @override
  void turnEnded() {}
  @override
  void cancelled(int completedSteps) {}
  @override
  void nonStreamedAnswer(String text) {}
  @override
  Future<ApprovalDecision> approve(Json event) async =>
      const ApprovalDecision('deny');
  @override
  Future<Json?> ask(Json question) async => null;
}
