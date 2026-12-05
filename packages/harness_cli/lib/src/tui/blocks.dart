part of 'app.dart';

extension _Blocks on _HarnessState {
  Component box(Component child) => monochrome
      ? child
      : Container(
          decoration: BoxDecoration(border: BoxBorder.all(color: Colors.gray)),
          child: child,
        );
  Component block(Block b) {
    final text = ui.clean(b.text);
    switch (b.kind) {
      case BlockKind.assistant:
        return MarkdownText(
          text,
          styleSheet: monochrome
              ? const MarkdownStyleSheet(
                  boldStyle: TextStyle(fontWeight: FontWeight.bold),
                )
              : null,
        );
      case BlockKind.user:
        return Text(
          'You  $text',
          style: const TextStyle(fontWeight: FontWeight.bold),
        );
      case BlockKind.tool:
        return box(
          Text(
            text,
            style: TextStyle(
              color: monochrome
                  ? null
                  : b is ToolBlock && b.mark == '✗'
                  ? Colors.red
                  : b is ToolBlock && b.mark == '✓'
                  ? Colors.green
                  : Colors.cyan,
            ),
          ),
        );
      case BlockKind.diff:
        final lines = text.split('\n'),
            limit =
                ui.agent.config.data['ui']?['diffPreviewLines'] as int? ?? 40;
        return box(
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final l in lines.take(expanded ? lines.length : limit))
                Text(
                  l,
                  style: TextStyle(
                    color: monochrome
                        ? null
                        : l.startsWith('+')
                        ? Colors.green
                        : l.startsWith('-')
                        ? Colors.red
                        : null,
                  ),
                ),
              if (!expanded && lines.length > limit)
                Text('… ${lines.length - limit} more lines · Ctrl+O to expand'),
            ],
          ),
        );
      case BlockKind.info:
        return box(Text(text));
      case BlockKind.notice:
        return Text(text);
    }
  }
}
