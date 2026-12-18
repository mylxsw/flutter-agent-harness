import '../app/approval_preview.dart';
import '../app/interactions.dart';
import '../app/redaction.dart';
import '../app/render.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io' show ProcessSignal;
import 'package:flutter_agent_harness/durable.dart';
import 'package:flutter_agent_harness/questions.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/session.dart';
import '../app/host.dart';

import '../app/controller.dart';
import '../app/init.dart' show LineSetupUi;
part 'prompts.dart';

class Repl extends AgentController implements AgentView, RemotePromptView {
  final Input input;
  final forced = Completer<int>();
  bool atPause = false, partial = false;
  String command = '';
  int previousProgress = -5000;
  late final screen = Screen(config);
  late final redactor = StreamRedactor(config.secrets);
  Repl(super.config, this.input, super.workspace, {super.connectSession}) {
    view = this;
    setupUi = () => LineSetupUi(config, input);
    if (config.host.terminal case final IoTerminal terminal) {
      runEditor = (body) async {
        input.discardPending();
        terminal.pauseInput();
        try {
          return await body();
        } finally {
          terminal.resumeInput();
        }
      };
    }
  }
  @override
  void info(String title, Json fields) => line(jsonEncode(fields));
  @override
  void notice(String message) => screen.write(message);
  @override
  void usageFooter(String message) => line('  $message');
  @override
  void usageReport(String message) => line(message);
  @override
  void cancelled(int completedSteps) => line('Turn cancelled.');
  @override
  void nonStreamedAnswer(String text) => line(text);

  @override
  void delta(String text) {
    if (!partial) write('\n');
    write(redactor.add(text));
    partial = true;
  }

  @override
  void finishStream() {
    final tail = redactor.flush();
    if (tail.isNotEmpty) write(tail);
    if (partial) write('\n');
    partial = false;
  }

  Completer<void>? _remoteTurnDone;

  Future<void> _waitForRemoteTurn() async {
    final done = _remoteTurnDone ??= Completer<void>();
    // Read EOF even while this terminal is watching a turn. Do not replace
    // the input reader used by the approval or question prompt.
    if (input.closed) {
      exiting = true;
      return;
    }
    await Future.any([done.future, input.ended]);
    if (input.closed) exiting = true;
  }

  @override
  void turnEnded() {
    if (connectSession == null) input.interrupt();
    _remoteTurnDone?.complete();
    _remoteTurnDone = null;
  }

  @override
  bool get acceptsRemoteResponse => !input.closed;

  @override
  void dismissRemotePrompt() => input.interrupt();
  @override
  Future<ApprovalDecision> approve(Json event) async {
    if (event['taskTitle'] case final String title) {
      final name = jsonEncode(title);
      line(l('Task approval for $name', '子任务审批：$name'));
    }
    final decision = await approval(event);
    _detachOnPromptEof();
    return decision;
  }

  @override
  Future<Json?> ask(Json value) async {
    if (value['taskTitle'] case final String title) {
      final name = jsonEncode(title);
      line(l('Task input for $name', '子任务输入：$name'));
    }
    final answer = await question(value);
    if (answer == null) _detachOnPromptEof();
    return answer;
  }

  void _detachOnPromptEof() {
    if (connectSession != null && input.closed && !forced.isCompleted) {
      exiting = true;
      forced.complete(0);
    }
  }

  @override
  void event(Json e) {
    switch (e['type']) {
      case 'toolProposed':
        finishStream();
        final args = e['arguments'] ?? {};
        if (e['name'] == 'run_command') {
          command = [args['executable'], ...args['args'] ?? []].join(' ');
          previousProgress = -5000;
        } else if (e['name'] == 'run_shell') {
          command = jsonEncode(args['command']);
          previousProgress = -5000;
        }
        line("  > ${e['name']} ${target(args)}");
      case 'compactionStarted':
        line('  (compacting context ...)');
      case 'compactionCommitted':
        line("  (context compacted: ${e['compactionId']})");
      case 'approvalRequested' || 'effectPreviewed':
        final diff = e['diff']?.toString().split('\n') ?? [];
        final limit = config.data['ui']?['diffPreviewLines'] as int? ?? 40;
        for (final l in diff.take(limit)) line('    $l');
        if (diff.length > limit)
          line(
            '    ... ${diff.length - limit} more lines; enter d for full diff.',
          );
      case 'inputReceived' when e['kind'] == 'steer':
        line("  Steering queued: ${e['text']}");
      case 'inputApplied' when e['kind'] == 'steer':
        line("  Steering delivered: ${e['text']}");
      case 'inputDiscarded' when e['kind'] == 'steer':
        line('  Steering discarded.');
      case 'approvalDecided':
        if (e['feedback'] case final String feedback) {
          line('  Rejection reason: $feedback');
        }
        if (e['ruleId'] != null || e['grantId'] != null)
          line(
            "Granted. Revoke with /rules revoke ${e['ruleId'] ?? e['grantId']}.",
          );
      case 'jobSpawned':
        line("    \$ $command (pid ${e['pid']})");
      case 'jobProgress':
        if (e['elapsedMs'] - previousProgress < 5000) break;
        previousProgress = e['elapsedMs'];
        line("    ... ${e['elapsedMs']} ms ${e['lastLine'] ?? ''}");
      case 'toolAttemptAborted':
        line("  < skipped (${e['reason']})");
      case 'toolFinished':
        if (e['name'] == 'ask_user') input.interrupt();
        line("  < ${toolResult(e['result'])}");
      case 'modelAttemptFailed' || 'modelAttemptAborted':
        if (partial) {
          finishStream();
          if (e['disposition'] == 'retry')
            line('  (partial response discarded; retrying)');
        }
    }
  }

  void interrupt() {
    final token = interruptibleTurn;
    if (atPause && token == null) {
      deferredPause = true;
      input.interrupt();
      return;
    }
    if (token == null) {
      exiting = true;
      input.interrupt();
      return;
    }
    if (token.cancelled) {
      line('Forced exit.');
      if (!forced.isCompleted) forced.complete(130);
      return;
    }
    line('Cancelling ...');
    token.cancel();
    input.interrupt();
  }

  Future<int> run() async {
    initialize();
    await attached;
    final terminal = config.host.terminal;
    var terminating = false;
    final signals = terminal is IoTerminal
        ? terminal.signals.listen((signal) {
            if (signal == ProcessSignal.sigterm) {
              terminating = true;
              exiting = true;
              if (connectSession == null) active?.cancel();
              input.discardPending();
              input.close();
              input.modes?.raw(false);
              if (!forced.isCompleted) forced.complete(143);
            } else {
              interrupt();
            }
          })
        : terminal.interruptEvents.listen((_) => interrupt());
    try {
      final code = await Future.any([loop(), forced.future]);
      return terminating ? 143 : code;
    } finally {
      await signals.cancel();
    }
  }

  Future<int> loop() async {
    DurableSession? recovered;
    while (!exiting) {
      try {
        // A session that stopped mid-turn is recovered before the prompt,
        // so an approval left open comes back as a pause right away.
        if (connectSession != null && active != null) {
          await _waitForRemoteTurn();
          continue;
        }
        final current = session;
        if (current != null &&
            expertOwner == null &&
            (current != recovered ||
                current.transcript.interrupted.isNotEmpty)) {
          try {
            await current.recover(onInputStatus: event);
            recovered = current;
          } on Object catch (e) {
            line('Error: $e');
          }
        }
        if (!deferredPause && session?.transcript.pause != null) {
          atPause = true;
          try {
            await pause();
          } finally {
            atPause = false;
          }
          continue;
        }
        write('you> ');
        var msg = (await input.next())?.trim();
        if (msg == null) {
          if (active != null && !input.closed && !exiting) continue;
          break;
        }
        while (msg!.endsWith('\\')) {
          write('...> ');
          final next = await input.next();
          if (next == null) {
            exiting = true;
            break;
          }
          msg = '${msg.substring(0, msg.length - 1)}\n$next';
        }
        if (exiting) break;
        if (msg.isEmpty) continue;
        msg = config.redact(msg);
        if (msg.startsWith('/') && !msg.startsWith('//')) {
          await slash(msg);
        } else {
          deferredPause = false;
          await turn(msg.startsWith('//') ? msg.substring(1) : msg);
        }
      } on SessionBusy {
        line(
          'Session is being used by another process. Use /new or /sessions.',
        );
      } on UnknownEffect catch (e) {
        line(
          'Open session ${e.session} with /resume and resolve the interrupted effect with /resolve ${e.call}.',
        );
      } catch (e) {
        line('error: ${e is FormatException ? e.message : e}');
      }
    }
    line('Bye.');
    return 0;
  }
}
