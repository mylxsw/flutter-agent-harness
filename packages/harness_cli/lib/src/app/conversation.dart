import 'dart:async';
import 'package:flutter_agent_harness/inputs.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'interactions.dart';
import 'approval_preview.dart' show resourceLabel;
import 'l10n.dart';
import 'render.dart';
import 'controller.dart';
import 'redaction.dart';
import 'sessions.dart';
import 'tool_summary.dart';

enum BlockKind {
  user,
  assistant,
  tool,
  diff,
  info,
  notice,
  welcome,
  interrupt,
  failure,
  compaction,
  usage,
}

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

class UserBlock extends Block {
  String? label;

  /// Number of `!` command outputs sent along with the message.
  final int attachments;
  UserBlock(String text, this.attachments) : super(BlockKind.user, text);
}

enum ToolState { running, ok, failed }

/// One tool call, rendered as a single aligned row.
class ToolBlock extends Block {
  final String name, arg;
  ToolState state = ToolState.running;
  String summary = '', change = '';
  String? diff, note;
  bool awaiting = false;
  final output = <String>[];
  String lastLine = '';
  final DateTime started;
  ToolBlock(this.name, this.arg, {DateTime? started})
    : started = started ?? DateTime.now(),
      super(BlockKind.tool, '');
  String get mark => switch (state) {
    ToolState.running => '…',
    ToolState.ok => '✓',
    ToolState.failed => '✗',
  };
  @override
  String get text => [
    '$mark $name  $arg${summary.isEmpty ? (change.isEmpty ? '' : '  $change') : '  $summary'}',
    if (note != null) note!,
    ...output.take(3),
  ].join('\n');
}

/// A model request failure: the only boxed error in the conversation.
class FailureBlock extends Block {
  String title, detail;
  bool resolved = false;
  FailureBlock(this.title, this.detail) : super(BlockKind.failure, '');
  @override
  String get text => '$title\n$detail';
}

class Option {
  final String label, value;
  final String? key;
  final bool enabled;

  /// Table cells; padded to shared column widths when present.
  final List<String> cells;

  /// Draws a rule above this row, separating it from the rows before.
  final bool divider;
  final Object? data;

  /// A group title: never selected, and hidden while filtering.
  final bool heading;

  /// Shown only while filtering, for long lists folded under a heading.
  final bool searchOnly;

  /// A group title that can be highlighted: Enter or → opens its settings.
  /// Hidden while filtering, like [heading].
  final bool group;

  /// A row that acts on the list itself, such as "show all": listed even
  /// while filtering, and never checked.
  final bool command;
  Option(
    this.label,
    this.value, {
    this.key,
    this.enabled = true,
    this.cells = const [],
    this.divider = false,
    this.data,
    this.heading = false,
    this.searchOnly = false,
    this.group = false,
    this.command = false,
  });
  String get search => [label, ...cells].join(' ');
}

enum PickerKind {
  list,
  approval,
  approvalReason,
  question,
  rules,
  tasks,
  help,
  confirm,
}

class Picker {
  final String title, detail;
  final List<Option> entries;
  final bool filterable;
  final bool releaseInputOnAnswer;
  final PickerKind kind;
  bool get runtimePrompt =>
      kind == PickerKind.approval ||
      kind == PickerKind.approvalReason ||
      kind == PickerKind.question;
  String filter = '';
  int detailOffset = 0;
  int? detailLineCount;
  final bool wrapDetail;
  bool showDetail = false;

  /// Shown beside the title, dimmed.
  String subtitle;

  /// Key help under the options.
  String hint;

  /// Column headings for [Option.cells].
  List<String> header;

  /// Lines previewing the highlighted option.
  List<(String, String, String)> Function(Option)? preview;

  /// The approval request this picker answers.
  Json? request;
  List<Option> get options {
    if (filter.isEmpty) return entries.where((e) => !e.searchOnly).toList();
    final q = filter.toLowerCase();
    final found = entries
        .where(
          (e) =>
              !e.heading &&
              !e.group &&
              !e.command &&
              (fuzzy
                  ? matchesWords(e.search, q)
                  : e.search.toLowerCase().contains(q)),
        )
        .toList();
    if (fuzzy) {
      // Rows containing each word outright come before looser matches.
      final words = q.split(RegExp(r'\s+')).where((w) => w.isNotEmpty);
      bool close(Option o) =>
          words.every((w) => o.label.toLowerCase().contains(w));
      final ranked = [...found.where(close), ...found.where((o) => !close(o))];
      found
        ..clear()
        ..addAll(ranked);
    }
    for (final extra in [
      ...custom?.call(filter) ?? const <Option>[],
      ...entries.where((e) => e.command),
    ]) {
      if (!found.any((o) => o.value == extra.value)) found.add(extra);
    }
    return found;
  }

  /// Match every word of the filter, letters in order but possibly apart.
  final bool fuzzy;

  /// Last rows offered while filtering, such as "use this as a custom ID".
  final List<Option> Function(String filter)? custom;

  /// Rows are checked with Space and Enter answers every checked value,
  /// one per line.
  final bool multi;
  final checked = <String>{};

  /// Extra keys answered with `ACTION DATA`, where DATA is the highlighted
  /// row's [Option.data]: `ctrl+f`, `ctrl+r`, `ctrl+t`, `ctrl+enter` or
  /// `right`. In a text prompt the typed text is the DATA. `ctrl+h` answers
  /// its value alone, whatever is highlighted.
  final Map<String, String> actions;

  /// Moves the highlight off a heading, in the direction of [step].
  void settle([int step = 1]) {
    final list = options;
    if (list.isEmpty) return;
    var i = selected.clamp(0, list.length - 1);
    while (list[i].heading) {
      final next = i + (step < 0 ? -1 : 1);
      if (next < 0 || next >= list.length) {
        step = -step;
        if (list.every((o) => o.heading)) return;
        continue;
      }
      i = next;
    }
    selected = i;
  }

  final bool textInput;

  /// A text prompt that hides all entered characters.
  final bool secret;
  final DateTime armed;
  final Completer<String?> answer = Completer();
  int selected = 0;
  Picker(
    this.title,
    this.entries, {
    this.filterable = false,
    this.releaseInputOnAnswer = false,
    this.kind = PickerKind.list,
    this.detail = '',
    this.wrapDetail = false,
    this.textInput = false,
    this.secret = false,
    this.subtitle = '',
    this.hint = '',
    this.header = const [],
    this.preview,
    this.request,
    this.fuzzy = false,
    this.custom,
    this.multi = false,
    this.actions = const {},
    String? initial,
    String? initialFilter,
    Duration delay = Duration.zero,
  }) : armed = DateTime.now().add(delay) {
    if (initialFilter != null) filter = initialFilter;
    final i = options.indexWhere(
      (o) => o.value == initial || o.data == initial,
    );
    selected = i < 0 ? 0 : i;
    settle();
  }
}

class ConversationScreen implements AgentView, RemotePromptView {
  final AgentController agent;
  final blocks = <Block>[];

  /// Blocks that stay at the top across `/new` and session switches.
  final intro = <Block>[];
  final tools = <String, ToolBlock>{};

  /// Size before the compaction in progress, for the "before → after" line.
  int? compactionBefore;
  void Function()? changed;
  final overlays = <Picker>[];
  Picker? get picker {
    final top = overlays.lastOrNull;
    // Only a standalone member picker can hand type-ahead to the composer.
    // An answered overlay still shields the picker below it until removal.
    if (overlays.length == 1 &&
        top?.releaseInputOnAnswer == true &&
        top!.answer.isCompleted) {
      return null;
    }
    return top;
  }

  StreamingBlock? partial;
  FailureBlock? failure;
  int lineCount = 0;
  Timer? _frame;
  Lang get l => agent.l;
  void detach() {
    changed = null;
    _frame?.cancel();
    _flashTimer?.cancel();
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
        .replaceAll(RegExp(r'[\uD800-\uDFFF]', unicode: true), '�'),
  );
  void push(Block block) {
    blocks.add(block);
    lineCount += 1 + '\n'.allMatches(block.text).length;
    changed?.call();
  }

  void add(BlockKind kind, String value) {
    if (value.trim().isEmpty) return;
    push(Block(kind, clean(value)));
  }

  @override
  void finishStream() {
    if (partial != null) {
      partial!.buffer.write(redactor.flush());
      dropBlank();
    }
  }

  /// A streamed reply that held only whitespace (common before a tool call)
  /// would draw an empty bullet; remove it.
  void dropBlank() {
    final p = partial;
    partial = null;
    if (p != null && p.text.trim().isEmpty) blocks.remove(p);
  }

  @override
  void turnEnded() {
    dismissRemotePrompt();
    settleRunning();
    changed?.call();
  }

  @override
  bool get acceptsRemoteResponse => true;

  @override
  void dismissRemotePrompt() {
    for (final p in overlays.where((p) => p.runtimePrompt)) {
      if (!p.answer.isCompleted) p.answer.complete(null);
    }
  }

  /// Calls still marked running when a turn ends were never executed.
  void settleRunning() {
    for (final b in tools.values) {
      if (b.state != ToolState.running) continue;
      b.state = ToolState.failed;
      b.summary = l('cancelled', '已取消');
    }
  }

  @override
  void cancelled(int completedSteps) {
    settleRunning();
    add(
      BlockKind.interrupt,
      l(
        'Interrupted. $completedSteps completed ${completedSteps == 1 ? 'step is' : 'steps are'} kept; steps not yet run were cancelled.',
        '已中断。已完成的 $completedSteps 步保留，未执行的步骤已取消。',
      ),
    );
  }

  /// True while [replay] rebuilds blocks from the journal. Live turns get
  /// their interrupt marker from the controller instead.
  bool replaying = false;
  int _replayedThrough = 0;

  final _steering = <Object?, UserBlock>{};
  final steeringDrafts = <String>[];

  void replay() {
    blocks
      ..clear()
      ..addAll(intro);
    lineCount = 0;
    tools.clear();
    _steering.clear();
    partial = null;
    failure = null;
    redactor.flush();
    replaying = true;
    _replayedThrough = 0;
    try {
      final pending = <Object?, List<Json>>{};
      final standalone = <Json>[];
      for (final row in agent.rows) {
        if (row['sequence'] case final int sequence)
          _replayedThrough = sequence;
        event(row);
        final run = row['runId'];
        final type = row['type'];
        if (row['standalone'] == true) {
          standalone.add(row);
          if (type == 'compactionCommitted') {
            agent.showUsageFooter(standalone);
            standalone.clear();
          }
        } else if (type == 'runFinished') {
          agent.showUsageFooter(pending.remove(run) ?? const []);
        } else if (type == 'configSnapshot' ||
            type == 'runPaused' ||
            type == 'runResumed' ||
            type is String &&
                type.startsWith('model') &&
                type != 'modelOutputDelta') {
          (pending[run] ??= []).add(row);
        }
      }
    } finally {
      replaying = false;
    }
    settleOpenCalls();
    changed?.call();
  }

  /// After a replay, calls without a result belong to an interrupted turn.
  void settleOpenCalls() {
    // A paused turn's calls are still waiting on you, not interrupted.
    if (agent.active != null || agent.session?.transcript.pause != null) return;
    for (final b in tools.values) {
      if (b.state != ToolState.running) continue;
      b.state = ToolState.failed;
      b.summary = l('interrupted', '已中断');
    }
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
  void usageFooter(String message) => add(BlockKind.usage, message);

  @override
  void usageReport(String message) => add(BlockKind.info, message);

  @override
  void nonStreamedAnswer(String text) {
    // The modelResponded event already adds the assistant block.
  }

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

  String errorTitle(Json error) {
    final status = error['httpStatus'];
    final kind = (error['kind'] ?? 'error').toString();
    final label = switch (kind) {
      'rateLimited' => l('too many requests', '请求过多'),
      'overloaded' || 'unavailable' => l('provider unavailable', '服务暂时不可用'),
      'authentication' || 'unauthorized' => l('authentication failed', '鉴权失败'),
      'timeout' => l('request timed out', '请求超时'),
      'network' => l('network error', '网络错误'),
      'contextOverflow' => l('context too long', '上下文超出上限'),
      'emptyResponse' => l('empty response', '模型返回为空'),
      'protocol' => l('unexpected response', '响应格式异常'),
      _ => kind,
    };
    return [if (status != null) '$status', label].join(' ');
  }

  @override
  void event(Json row) {
    if (!replaying &&
        agent.connectSession != null &&
        row['sequence'] is int &&
        (row['sequence'] as int) <= _replayedThrough)
      return;
    final id = row['toolCallId']?.toString() ?? '';
    switch (row['type']) {
      case 'runFinished' when replaying && row['status'] == 'cancelled':
        cancelled(completedSteps(agent.rows, row['runId']?.toString() ?? ''));
      case 'inputReceived' when row['kind'] == 'steer':
        final text = (row['text'] ?? '').toString();
        final reason = row['source'] == InputInbox.terminalSteering
            ? null
            : RegExp(
                r'^I denied the \S+ call on .*?\. Instead: ',
                dotAll: true,
              ).firstMatch(text);
        final shown = reason == null ? text : text.substring(reason.end);
        if (shown.trim().isNotEmpty) {
          final block = UserBlock(clean(shown), 0)
            ..label = l('Steering queued', '引导已排队');
          _steering[row['inputId']] = block;
          push(block);
        }
      case 'inputApplied' when row['kind'] == 'steer':
        _steering[row['inputId']]?.label = l('Steering delivered', '引导已送达');
      case 'inputDiscarded':
        final block = _steering[row['inputId']];
        if (block != null) {
          block.label = l('Steering discarded', '引导已丢弃');
          if (!replaying &&
              row['source'] == InputInbox.terminalSteering &&
              row['protectedInput'] != true) {
            steeringDrafts.add(block.text);
          }
        }
      case 'runStarted':
        final promoted = _steering[row['inputId']];
        if (promoted != null) {
          promoted.label = l('Steering sent as a new turn', '引导已作为新轮发送');
          failure = null;
          break;
        }
        final raw = (row['message'] ?? '').toString();
        final text = visibleMessage(raw);
        final shared = shellContext.firstMatch(raw);
        if (text.trim().isNotEmpty || shared != null)
          push(
            UserBlock(
              clean(text),
              shared == null
                  ? 0
                  : '<terminal-output '.allMatches(shared[0]!).length,
            ),
          );
        failure = null;
      case 'modelResponded':
        if (row['purpose'] == 'compaction') break;
        final answer = row['kind'] == 'call' ? row['content'] : row['text'];
        if (partial != null) partial!.buffer.write(redactor.flush());
        if (partial == null && answer is String) {
          add(BlockKind.assistant, answer);
        }
        dropBlank();
        if (failure != null && !failure!.resolved) {
          failure!
            ..resolved = true
            ..detail = l('Recovered on retry.', '重试后已恢复。');
          failure = null;
        }
      case 'modelAttemptFailed' || 'modelAttemptAborted':
        if (partial != null) {
          redactor.flush();
          if (row['type'] == 'modelAttemptFailed')
            notice(l('Partial response discarded.', '已丢弃不完整的回复。'));
          partial = null;
        }
        // A failed summary attempt does not stop the turn; the runtime
        // falls back to mechanical compaction and reports compactionFailed.
        if (row['type'] == 'modelAttemptFailed' &&
            row['purpose'] != 'compaction') {
          final error = (row['error'] as Json?) ?? {};
          final disposition = row['disposition'];
          final attempt = row['attempt'] ?? 1;
          final wait = error['retryAfterMs'];
          final provider = agent.profile['provider'];
          final title =
              '${l('Model request failed', '模型请求失败')}  ${errorTitle(error)} ($provider)';
          final detail = switch (disposition) {
            'retry' => [
              wait is int
                  ? l(
                      'Retrying in ${(wait / 1000).ceil()} s (attempt ${attempt + 1})',
                      '${(wait / 1000).ceil()} 秒后自动重试（第 ${attempt + 1} 次）',
                    )
                  : l(
                      'Retrying automatically (attempt ${attempt + 1})',
                      '正在自动重试（第 ${attempt + 1} 次）',
                    ),
              l('/model to switch', '/model 换模型'),
              l('Esc gives up', 'Esc 放弃'),
            ].join(' · '),
            'pause' => l(
              'Turn paused · Enter retries · /model switches model',
              '本轮已暂停 · Enter 重试 · /model 换模型',
            ),
            _ => l(
              'This turn stopped · send the message again or /model to switch',
              '本轮已结束 · 可以重新发送，或 /model 换模型',
            ),
          };
          if (failure != null && !failure!.resolved) {
            failure!
              ..title = title
              ..detail = detail;
          } else {
            failure = FailureBlock(title, detail);
            push(failure!);
          }
        }
      case 'toolProposed':
        // A call resumed from a pause is proposed again under the same id;
        // keep one row for it.
        final earlier = tools[id];
        if (earlier != null) blocks.remove(earlier);
        // One row per call: a multi-line argument (a heredoc, a script)
        // shows its first line; the approval panel shows all of it.
        final lines = clean(target(row['arguments'] ?? {})).trim().split('\n');
        final b = ToolBlock(
          clean(row['name'].toString()),
          lines.length == 1 ? lines.first : '${lines.first.trimRight()} …',
        );
        push(b);
        tools[id] = b;
      case 'toolAttemptAborted':
        if (tools[id] case final block?) {
          block.state = ToolState.failed;
          block.summary = l('Paused before execution', '已在执行前暂停');
          block.awaiting = false;
          block.lastLine = '';
          block.note = null;
        }
      case 'toolFinished' || 'toolReconciled':
        final b = tools[id], result = row['result'] as Json? ?? {};
        if (b != null) {
          final args = (row['arguments'] as Json?) ?? {};
          final outcome = describeTool(b.name, args, result, l, diff: b.diff);
          b.state = outcome.ok ? ToolState.ok : ToolState.failed;
          b.summary = clean(outcome.summary);
          b.output
            ..clear()
            ..addAll(outcome.output.map(clean));
          final status = result['status'];
          b.note =
              !outcome.ok &&
                  status != 'denied' &&
                  status != 'cancelled' &&
                  result['exitCode'] == null
              ? l(
                  'The model sees this result and will handle it.',
                  '结果已交给模型，它会自己处理，不需要你操作',
                )
              : null;
          b.lastLine = '';
          b.awaiting = false;
        }
      case 'jobSpawned' || 'jobProgress':
        final b = tools[id];
        if (b != null) {
          final last = clean(row['lastLine'] ?? '');
          if (last.isNotEmpty) b.lastLine = last;
        }
      case 'approvalDecided':
        final feedback = row['feedback'];
        if (feedback is String) {
          push(
            UserBlock(clean(feedback), 0)
              ..label = l('Rejection reason', '拒绝理由'),
          );
        }
        tools[id]?.awaiting = false;
      case 'approvalRequested' || 'effectPreviewed':
        if (row['type'] == 'approvalRequested') tools[id]?.awaiting = true;
        final diff = row['diff'];
        if (diff is String) {
          final b = tools[id];
          if (b != null) {
            b.diff = clean(diff);
            final (a, r, _) = diffStats(diff);
            b.change = '+$a −$r';
          } else {
            add(BlockKind.diff, diff);
          }
        }
      case 'compactionFailed' when row['reason'] != 'cancelled':
        notice(
          l(
            'Could not summarize older messages; trimmed them instead.',
            '没能总结较早的消息，已改为直接裁剪。',
          ),
        );
      case 'compactionStarted':
        compactionBefore = row['estimateBefore'] as int?;
      case 'compactionCommitted':
        final after = row['estimateAfter'], before = compactionBefore;
        compactionBefore = null;
        String k(int n) => '~${(n / 1000).round()}k';
        add(
          BlockKind.compaction,
          [
            l('Context compacted', '上下文已压缩'),
            if (after is int && before != null)
              '${k(before)} → ${k(after)} tok'
            else if (after is int)
              l('now ${k(after)} tok', '现在约 ${k(after)} tok'),
            l('goal, changed files and open items kept', '保留目标、改动文件、待办'),
          ].join(' · '),
        );
    }
    changed?.call();
  }

  Future<String?> choose(Picker value) async {
    overlays.add(value);
    changed?.call();
    try {
      return await value.answer.future;
    } finally {
      lastFilter = value.filter;
      overlays.remove(value);
      changed?.call();
    }
  }

  /// The filter typed into the last picker that closed.
  String lastFilter = '';

  /// A short status shown in place of the usual one, such as the favorite
  /// Ctrl+P just switched to.
  String? flash;
  Timer? _flashTimer;
  void flashStatus(
    String text, [
    Duration duration = const Duration(seconds: 3),
  ]) {
    flash = text;
    _flashTimer?.cancel();
    _flashTimer = Timer(duration, () {
      flash = null;
      changed?.call();
    });
    changed?.call();
  }

  void resolve(String? value) {
    final pending = picker?.answer;
    if (pending != null && !pending.isCompleted) pending.complete(value);
  }

  @override
  Future<ApprovalDecision> approve(Json e) async {
    final offers = e['offers'] as List;
    final resource = clean(resourceLabel(e['resource'] ?? {}));
    final command = e['name'] == 'run_command';
    // As in the approved design, and the same in every panel: 1 once,
    // 2 this session, 3 deny and explain. A workspace-wide rule is never
    // one key away; a skipped number is simply not offered.
    final options = [
      Option(l('Allow once', '允许这一次'), 'once', key: '1'),
      if (offers.contains('session'))
        Option(
          command
              ? l('Allow for this session: $resource', '本会话内总是允许 $resource')
              : l(
                  'Allow, and don\'t ask again this session for $resource',
                  '允许，并且本会话内不再询问 $resource',
                ),
          'session',
          key: '2',
        ),
      Option(
        l('No, and tell it what to do instead…', '不允许，告诉它该怎么改…'),
        'explain',
        key: '3',
      ),
    ];
    final picker = Picker(
      l('Approval required', '需要你的确认'),
      options,
      detail: clean(e['diff'] ?? ''),
      kind: PickerKind.approval,
      request: e,
      delay: Duration(
        milliseconds: agent.config.data['ui']?['approvalArmMs'] ?? 400,
      ),
    );
    final answer = await choose(picker) ?? 'deny';
    if (answer != 'explain') {
      return ApprovalDecision(offers.contains(answer) ? answer : 'deny');
    }
    final reason = await choose(
      Picker(
        l(
          'What should it do instead? (Enter sends, Esc skips)',
          '它应该怎么做？（Enter 发送，Esc 跳过）',
        ),
        [],
        kind: PickerKind.approvalReason,
        textInput: true,
        delay: Duration(
          milliseconds: agent.config.data['ui']?['approvalArmMs'] ?? 400,
        ),
      ),
    );
    return ApprovalDecision(
      'deny',
      reason: reason == null ? null : clean(reason),
    );
  }

  @override
  Future<Json?> ask(Json e) async {
    final choices = e['options'] as List? ?? [];
    final value = await choose(
      Picker(
        clean(e['question']),
        [
          for (final (i, c) in choices.indexed)
            Option(
              clean(c['label']),
              c['id'],
              // With ten or more, "1" could be the start of "12".
              key: choices.length <= 9 ? '${i + 1}' : null,
            ),
          if (choices.isNotEmpty)
            Option(l('Decline to answer', '不回答'), '/decline'),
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

/// Whether every word of [query] appears in [text], letters in order.
bool matchesWords(String text, String query) {
  final t = text.toLowerCase();
  for (final word in query.toLowerCase().split(RegExp(r'\s+'))) {
    if (word.isEmpty) continue;
    var i = 0;
    for (final ch in word.split('')) {
      i = t.indexOf(ch, i);
      if (i < 0) return false;
      i++;
    }
  }
  return true;
}
