import 'dart:async';
import '../app/conversation.dart';
import '../app/l10n.dart';

/// Demo mode: pre-written flows rendered with the real conversation
/// components. Nothing here calls a model, writes the journal or touches
/// files; every row is staged in memory.
class DemoPlayer {
  final ConversationScreen ui;
  final void Function() refresh;
  DemoPlayer(this.ui, this.refresh);
  Lang get l => ui.l;
  bool running = false, cancelled = false;

  /// What the progress line says while a flow plays.
  String activity = '';
  ToolBlock? current;

  void cancel() {
    if (running) cancelled = true;
  }

  Future<void> pause(int ms) async {
    final end = DateTime.now().add(Duration(milliseconds: ms));
    while (!cancelled && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 40));
    }
  }

  Future<void> say(String text) async {
    if (cancelled) return;
    activity = l('Replying', '正在回复');
    final words = RegExp(r'\s+|[^\s]{1,4}').allMatches(text).map((m) => m[0]!);
    for (final w in words) {
      if (cancelled) break;
      ui.delta(w);
      await Future<void>.delayed(const Duration(milliseconds: 18));
    }
    ui.finishStream();
    refresh();
  }

  Future<ToolBlock?> tool(
    String name,
    String arg,
    String summary, {
    bool ok = true,
    int ms = 500,
    List<String> output = const [],
    String? diff,
  }) async {
    if (cancelled) return null;
    activity = l('Running $name', '运行 $name');
    final b = ToolBlock(name, arg);
    current = b;
    ui.push(b);
    await pause(ms);
    current = null;
    if (cancelled) return b;
    b
      ..state = ok ? ToolState.ok : ToolState.failed
      ..summary = summary
      ..diff = diff;
    b.output.addAll(output);
    refresh();
    return b;
  }

  void interrupted(ToolBlock? b, int seconds, int done) {
    if (b != null && b.state == ToolState.running) {
      b
        ..state = ToolState.failed
        ..summary = l(
          'interrupted · ${seconds}s · exit 130',
          '已中断 · ${seconds}s · 退出码 130',
        );
    }
    ui.cancelled(done);
  }

  Future<void> handle(String message) async {
    running = true;
    cancelled = false;
    try {
      final choice = int.tryParse(message.trim());
      if (choice != null && choice >= 1 && choice <= 4) {
        ui.push(UserBlock(message.trim(), 0));
        await play(choice);
      } else {
        ui.push(UserBlock(ui.clean(message), 0));
        await intro();
      }
    } finally {
      for (final b in ui.blocks.whereType<ToolBlock>()) {
        if (b.state == ToolState.running) {
          b
            ..state = ToolState.failed
            ..summary = l('cancelled', '已取消');
        }
      }
      ui.finishStream();
      running = false;
      cancelled = false;
      activity = '';
      refresh();
    }
  }

  Future<void> intro() async {
    await say(
      l(
        'This is demo mode, so I don\'t really understand your message. A real model works like this:',
        '这是演示模式，我不会真正理解你的问题。真实模型会像下面这样工作：',
      ),
    );
    await tool(
      'list_dir',
      '.',
      l('9 entries · demo data', '9 项 · 演示数据'),
      ms: 400,
    );
    await tool(
      'read_file',
      'README.md',
      l('54 lines · demo data', '54 行 · 演示数据'),
      ms: 400,
    );
    await say(
      l(
        'Then it explains the project layout, how to run it and what to do next in a few sentences.',
        '然后用几句话讲清项目结构、怎么运行、下一步可以做什么。',
      ),
    );
    if (cancelled) return;
    final pick = await ui.choose(menu());
    if (pick != null && !cancelled) await play(int.parse(pick));
  }

  Picker menu() => Picker(
    l('Which flow would you like to see?', '想看哪一段流程？'),
    [
      for (final (i, (title, detail)) in flows.indexed)
        Option(title, '${i + 1}', key: '${i + 1}', cells: [title, detail]),
    ],
    kind: PickerKind.question,
    subtitle: l('about 20 seconds each', '每段约 20 秒'),
    hint: l(
      '1–4 choose · Esc close · /model switches to a real model',
      '1–4 选择 · Esc 关闭 · /model 切到真实模型',
    ),
  );

  List<(String, String)> get flows => [
    (
      l('Read code and explain', '读代码并解释'),
      l('tool calls, folded output, Markdown', '工具调用、折叠输出、Markdown'),
    ),
    (l('Change a file', '改文件'), l('inline diff and approval', '内联 diff 与权限审批')),
    (
      l('Fix a failing command', '运行命令失败后自我修复'),
      l('failure output, retry', '失败输出、重试'),
    ),
    (
      l('Interrupt and queue', '长任务中打断与排队'),
      l('Esc, queued messages', 'Esc、排队消息'),
    ),
  ];

  Future<void> play(int flow) async {
    switch (flow) {
      case 1:
        await say(
          l(
            'I\'ll look at the layout and the entry point, then run the tests.',
            '我先看目录结构和入口文件，再跑一下测试。',
          ),
        );
        await tool('list_dir', 'lib/', l('14 entries', '14 项'));
        await tool('read_file', 'lib/main.dart', l('86 lines', '86 行'));
        await tool('search_text', 'TODO', l('3 matches', '3 处匹配'), ms: 300);
        await tool(
          'run_command',
          'dart test',
          '${l('exit 1', '退出码 1')} · 4.1s',
          ok: false,
          ms: 1400,
          output: [
            '00:03 +4 -2: Some tests failed.',
            '✗ GET /orders?page=0 returns 500',
            '✗ GET /orders?page=-1 returns 500',
            ...List.filled(18, '  …'),
          ],
        );
        await say(
          l(
            '**Found it:** `OrderService.list` doesn\'t validate the page number.\n\n'
                '- `offset = (page - 1) * size` is negative when `page <= 0`\n'
                '- the driver throws `RangeError`, which becomes a 500\n\n'
                'Fix:\n\n1. validate `page >= 1` in the route and return 400\n'
                '2. guard again in the service\n\n'
                'Each tool call is one row; only failures show a few lines. Press **Ctrl+O** to expand all output.',
            '**原因找到了：**`OrderService.list` 没有校验页码。\n\n'
                '- `offset = (page - 1) * size` 在 `page <= 0` 时为负数\n'
                '- 数据库驱动抛出 `RangeError`，被包装成 500\n\n'
                '修复方案：\n\n1. 路由层校验 `page >= 1`，不合法返回 400\n'
                '2. 服务层再做一次兜底\n\n'
                '每次工具调用占一行，只有失败时才露出几行输出，按 **Ctrl+O** 展开全部。',
          ),
        );
      case 2:
        await say(
          l('I\'ll add parameter validation to the route.', '我来给路由层加上参数校验。'),
        );
        await tool(
          'read_file',
          'lib/routes/orders.dart',
          l('86 lines', '86 行'),
        );
        if (cancelled) return;
        const diff =
            '--- a/lib/routes/orders.dart\n+++ b/lib/routes/orders.dart\n'
            '@@ -39,4 +39,9 @@\n'
            '   final q = request.url.queryParameters;\n'
            '   final page = int.tryParse(q[\'page\'] ?? \'\') ?? 1;\n'
            '-  final size = int.tryParse(q[\'size\'] ?? \'\') ?? 20;\n'
            '+  final size = int.tryParse(q[\'size\'] ?? \'\') ?? defaultPageSize;\n'
            '+  if (page < 1 || size < 1 || size > 100) {\n'
            '+    return Response(400, body: jsonEncode({\n'
            '+      \'error\': \'page must be >= 1 and size in [1, 100]\',\n'
            '+    }));\n'
            '+  }\n'
            '   final result = await orders.list(page: page, size: size);';
        final b = ToolBlock('edit_file', 'lib/routes/orders.dart')
          ..diff = diff
          ..change = '+6 −1';
        ui.push(b);
        activity = l('Waiting for your decision', '等待你的决定');
        final answer = await ui.approve({
          'offers': ['once', 'session'],
          'role': 'write',
          'name': 'edit_file',
          'resource': {'path': 'lib/routes/orders.dart'},
          'diff': diff,
          'demo': true,
        });
        if (cancelled) return;
        if (answer == 'deny') {
          b
            ..state = ToolState.failed
            ..summary = l('denied', '已拒绝');
          await say(
            l(
              'Understood, I won\'t change that file. With a real model, the reason you type after pressing n is sent back so it can adjust.',
              '好的，我不改这个文件。真实模型下，按 n 后输入的理由会直接回传给模型，让它换个改法。',
            ),
          );
        } else {
          b
            ..state = ToolState.ok
            ..summary = '+6 −1';
          await say(
            l(
              'Done. Approvals appear right in the conversation: read the diff, press one key. Option 2 turns this into a session rule and 3 (when offered) a workspace rule; review either with `/rules`.',
              '改好了。审批就出现在对话里：先看 diff，再按一个键。选 2 会变成会话规则，3（如果提供）是工作区规则，都可以用 `/rules` 查看和撤销。',
            ),
          );
        }
      case 3:
        await tool(
          'run_command',
          'dart test',
          '${l('exit 1', '退出码 1')} · 3.2s',
          ok: false,
          ms: 1200,
          output: [
            '✗ GET /orders?page=0 returns 500',
            '✗ GET /orders?page=-1 returns 500',
            '00:03 +4 -2: Some tests failed.',
          ],
        );
        await say(
          l(
            'Two cases fail: the offset goes negative when `page <= 0`. Fixing it.',
            '两个用例失败：`page <= 0` 时偏移量为负。我来修一下。',
          ),
        );
        final edit = await tool(
          'edit_file',
          'lib/services/order_service.dart',
          l('text to replace not found', '没找到要替换的文本'),
          ok: false,
        );
        edit?.note = l(
          'The model sees this result and will handle it.',
          '结果已交给模型，它会自己处理，不需要你操作',
        );
        await tool(
          'read_file',
          'lib/services/order_service.dart',
          l('215 lines', '215 行'),
        );
        await tool('edit_file', 'lib/services/order_service.dart', '+3 −1');
        await tool(
          'run_command',
          'dart test',
          '${l('6/6 passed', '6/6 通过')} · 3.0s',
          ms: 1200,
        );
        await say(
          l(
            'All tests pass. When something fails the model reads the output, fixes it and reruns; you only review the result.',
            '测试全部通过。失败时模型会自己读输出、修改、重跑，你只需要看结果。',
          ),
        );
      case 4:
        await say(
          l(
            'Running the full test suite; this takes a while. Try typing a message (it is queued) or press **Esc** to interrupt.',
            '我来跑一遍完整测试，需要一会儿。试试输入一条消息（会排队），或者按 **Esc** 中断。',
          ),
        );
        if (cancelled) return;
        activity = l('Running run_command', '运行 run_command');
        final b = ToolBlock('run_command', 'dart test --reporter expanded');
        current = b;
        ui.push(b);
        final start = DateTime.now();
        for (var i = 1; i <= 60 && !cancelled; i++) {
          b.lastLine =
              '00:${i.toString().padLeft(2, '0')} +${i * 3}: orders ${i * 3}';
          refresh();
          await pause(500);
        }
        current = null;
        if (cancelled) {
          interrupted(b, DateTime.now().difference(start).inSeconds, 1);
          return;
        }
        b
          ..state = ToolState.ok
          ..summary = '${l('180 passed', '180 通过')} · 30s'
          ..lastLine = '';
        await say(l('All 180 tests pass.', '180 个测试全部通过。'));
    }
  }
}
