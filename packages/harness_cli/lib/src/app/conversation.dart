import 'dart:async';
import 'dart:convert';
import 'package:flutter_agent_harness/runtime.dart';
import 'interactions.dart';
import 'render.dart';
import 'controller.dart';
import 'redaction.dart';

enum BlockKind { user, assistant, tool, diff, info, notice }

class Block {
  final BlockKind kind;
  String text;
  Block(this.kind, this.text);
}

class StreamingBlock extends Block {
  final buffer = StringBuffer();
  StreamingBlock() : super(BlockKind.assistant, '');
  @override
  String get text => buffer.toString();
}

class ToolBlock extends Block {
  final String summary;
  String mark = '…', change = '', result = '', process = '';
  final tail = <String>[];
  ToolBlock(this.summary) : super(BlockKind.tool, summary);
  @override
  String get text => [
    '$mark $summary${change.isEmpty ? '' : ' · $change'}',
    if (process.isNotEmpty) process,
    if (result.isNotEmpty) result,
    ...tail,
  ].join('\n');
}

class Option {
  final String label, value;
  final String? key;
  final bool enabled;
  Option(this.label, this.value, {this.key, this.enabled = true});
}

enum PickerKind { list, approval, question, rules, help, confirm }

class Picker {
  final String title, detail;
  final List<Option> entries;
  final bool filterable;
  final PickerKind kind;
  bool get runtimePrompt =>
      kind == PickerKind.approval || kind == PickerKind.question;
  String filter = '';
  int detailOffset = 0;
  bool showDetail = false;
  List<Option> get options => filter.isEmpty
      ? entries
      : entries
            .where((e) => e.label.toLowerCase().contains(filter.toLowerCase()))
            .toList();
  final bool textInput;
  final DateTime armed;
  final Completer<String?> answer = Completer();
  int selected = 0;
  Picker(
    this.title,
    this.entries, {
    this.filterable = false,
    this.kind = PickerKind.list,
    this.detail = '',
    this.textInput = false,
    Duration delay = Duration.zero,
  }) : armed = DateTime.now().add(delay);
}

String resourceLabel(Map resource) {
  if (resource['path'] is String) return resource['path'];
  final args = [
    resource['resolved'] ?? resource['executable'],
    ...(resource['argsPrefix'] ?? []),
  ].whereType<String>();
  final command = args
      .map(
        (arg) => RegExp(r'^[a-zA-Z0-9_./:=+-]+$').hasMatch(arg)
            ? arg
            : jsonEncode(arg),
      )
      .join(' ');
  return resource['cwd'] == null
      ? command
      : '$command (cwd ${resource['cwd']})';
}

class ConversationScreen implements AgentView {
  final AgentController agent;
  final blocks = <Block>[];
  final tools = <String, ToolBlock>{};
  void Function()? changed;
  final overlays = <Picker>[];
  Picker? get picker => overlays.lastOrNull;
  StreamingBlock? partial;
  int lineCount = 0;
  Timer? _frame;
  void detach() {
    changed = null;
    _frame?.cancel();
    for (final picker in overlays) {
      if (!picker.answer.isCompleted) picker.answer.complete(null);
    }
  }

  late final redactor = StreamRedactor(agent.config.secrets);
  ConversationScreen(this.agent);
  String clean(String value) => agent.config.redact(
    agent.config
        .redact(value)
        .replaceAll('\r\n', '\n')
        .replaceAll('\t', '    ')
        .replaceAll(
          RegExp(
            r'\x1b\[[0-?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|[\x00-\x09\x0b-\x1f\x7f-\x9f]',
          ),
          '',
        )
        .replaceAll(RegExp(r'[\uD800-\uDFFF]', unicode: true), '\ufffd'),
  );
  void add(BlockKind kind, String value) {
    if (value.trim().isEmpty) return;
    blocks.add(Block(kind, clean(value)));
    lineCount += 1 + '\n'.allMatches(value).length;
    changed?.call();
  }

  @override
  void finishStream() {
    if (partial != null) {
      partial!.buffer.write(redactor.flush());
      partial = null;
    }
  }

  @override
  void turnEnded() {
    for (final p in overlays.where((p) => p.runtimePrompt)) {
      if (!p.answer.isCompleted) p.answer.complete(null);
    }
    changed?.call();
  }

  void replay() {
    blocks.clear();
    lineCount = 0;
    tools.clear();
    partial = null;
    redactor.flush();
    for (final row in agent.rows) {
      event(row);
    }
    changed?.call();
  }

  @override
  void info(String title, Json values) {
    final lines = <String>[title];
    void fields(Map values, String prefix) {
      for (final entry in values.entries) {
        final key = '$prefix${entry.key}';
        if (entry.value is Map) {
          fields(entry.value, '$key.');
        } else {
          lines.add('$key  ${entry.value}');
        }
      }
    }

    fields(values, '');
    add(BlockKind.info, lines.join('\n'));
  }

  @override
  void notice(String message) => add(BlockKind.notice, message.trimRight());
  @override
  void delta(String text) {
    if (partial == null) {
      partial = StreamingBlock();
      lineCount++;
      blocks.add(partial!);
    }
    partial!.buffer.write(redactor.add(text));
    lineCount += '\n'.allMatches(text).length;
    if (changed != null)
      _frame ??= Timer(const Duration(milliseconds: 16), () {
        _frame = null;
        changed?.call();
      });
  }

  @override
  void event(Json row) {
    final id = row['toolCallId']?.toString() ?? '';
    switch (row['type']) {
      case 'runStarted':
        add(BlockKind.user, row['message'] ?? '');
      case 'modelResponded':
        if (row['purpose'] == 'compaction') break;
        final answer = row['kind'] == 'call' ? row['content'] : row['text'];
        if (partial != null) partial!.buffer.write(redactor.flush());
        if (partial == null && answer is String) {
          add(BlockKind.assistant, answer);
        }
        partial = null;
      case 'modelAttemptFailed' || 'modelAttemptAborted':
        if (partial != null) {
          redactor.flush();
          notice('Partial response discarded; retrying.');
          partial = null;
        }
      case 'toolProposed':
        final b = ToolBlock(
          clean("${row['name']}  ${target(row['arguments'] ?? {})}"),
        );
        blocks.add(b);
        tools[id] = b;
      case 'toolFinished' || 'toolReconciled':
        final b = tools[id], result = row['result'] as Json? ?? {};
        if (b != null) {
          final status = result['status'] ?? 'ok', code = result['exitCode'];
          b.mark = status == 'denied'
              ? '⊘'
              : status == 'cancelled'
              ? '■'
              : status == 'ok' && (code == null || code == 0)
              ? '✓'
              : '✗';
          b.result = clean(
            code == null
                ? toolResult(result)
                : "exit $code · ${(result['durationMs'] ?? 0) / 1000}s",
          );
          if (b.tail.length > 1) b.tail.removeRange(0, b.tail.length - 1);
        }
      case 'jobSpawned' || 'jobProgress':
        final b = tools[id];
        if (b != null) {
          if (row['pid'] != null) b.process = "pid ${row['pid']}";
          if (row['elapsedMs'] != null)
            b.process =
                "${b.process.split(' · ').first} · ${row['elapsedMs']} ms";
          final last = clean(row['lastLine'] ?? '');
          if (last.isNotEmpty && b.tail.lastOrNull != last) {
            b.tail.add(last);
            if (b.tail.length > 5) b.tail.removeAt(0);
          }
        }
      case 'approvalRequested' || 'effectPreviewed':
        final diff = row['diff'];
        if (diff is String) {
          final lines = diff.split('\n');
          final additions = lines
              .where((l) => l.startsWith('+') && !l.startsWith('+++'))
              .length;
          final removals = lines
              .where((l) => l.startsWith('-') && !l.startsWith('---'))
              .length;
          tools[id]?.change = '+$additions −$removals';
          add(BlockKind.diff, diff);
        }
    }
    changed?.call();
  }

  Future<String?> choose(Picker value) async {
    overlays.add(value);
    changed?.call();
    try {
      return await value.answer.future;
    } finally {
      overlays.remove(value);
      changed?.call();
    }
  }

  void resolve(String? value) {
    final pending = picker?.answer;
    if (pending != null && !pending.isCompleted) pending.complete(value);
  }

  @override
  Future<String> approve(Json e) async {
    final offers = e['offers'] as List;
    return await choose(
          Picker(
            'Approval required',
            [
              Option('Yes, once', 'once', key: 'y'),
              if (offers.contains('session'))
                Option('Yes, for this session', 'session', key: 's'),
              if (offers.contains('workspace'))
                Option('Always in this workspace', 'workspace', key: 'a'),
              Option('No, deny', 'deny', key: 'n'),
            ],
            detail: clean(
              "${e['role']} · ${e['name']} · ${resourceLabel(e['resource'])}\n${e['diff'] ?? ''}",
            ),
            kind: PickerKind.approval,
            delay: Duration(
              milliseconds: agent.config.data['ui']?['approvalArmMs'] ?? 400,
            ),
          ),
        ) ??
        'deny';
  }

  @override
  Future<Json?> ask(Json e) async {
    final choices = e['options'] as List? ?? [];
    final value = await choose(
      Picker(
        clean(e['question']),
        [
          for (final (i, c) in choices.indexed)
            Option('${i + 1}. ${clean(c['label'])}', c['id']),
          if (choices.isNotEmpty) Option('Decline to answer', '/decline'),
        ],
        kind: PickerKind.question,
        textInput: choices.isEmpty,
      ),
    );
    if (value == null) {
      agent.deferredPause = true;
      return null;
    }
    if (value == '/decline') return {'decline': true};
    return choices.isEmpty ? {'text': clean(value)} : {'choice': value};
  }
}
