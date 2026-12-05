import 'package:markdown/markdown.dart' as md;
import 'package:nocterm/nocterm.dart';

class AssistantMarkdown extends StatefulComponent {
  final String text;
  final bool monochrome;
  const AssistantMarkdown(this.text, {required this.monochrome});

  @override
  State<AssistantMarkdown> createState() => _AssistantMarkdownState();
}

class _AssistantMarkdownState extends State<AssistantMarkdown> {
  String? _lastText;
  bool? _lastMonochrome;
  MarkdownStyleSheet? _style;

  @override
  Component build(BuildContext context) {
    if (_lastText != component.text ||
        _lastMonochrome != component.monochrome) {
      _lastText = component.text;
      _lastMonochrome = component.monochrome;
      _style = component.monochrome
          ? const MarkdownStyleSheet(
              boldStyle: TextStyle(fontWeight: FontWeight.bold),
            )
          : null;
      if (_possibleList.hasMatch(component.text)) {
        final document = md.Document(
          extensionSet: md.ExtensionSet.gitHubFlavored,
          encodeHtml: false,
        );
        final markers = _listMarkers(document.parse(component.text)).toList();
        if (markers.any((m) => m != _bullet)) {
          _style = _ListMarkerStyle(
            _style ?? MarkdownStyleSheet.terminal(),
            markers,
          );
        }
      }
    }
    return MarkdownText(component.text, styleSheet: _style);
  }
}

final _possibleList = RegExp(r'[0-9][.)](?:\s|$)');
const _bullet = '• ';

Iterable<String> _listMarkers(List<md.Node> nodes) sync* {
  for (final node in nodes.whereType<md.Element>()) {
    final children = node.children;
    if (children == null) continue;
    if (node.tag == 'ol' || node.tag == 'ul') {
      var ordinal = int.tryParse(node.attributes['start'] ?? '') ?? 1;
      for (final item in children.whereType<md.Element>()) {
        if (item.tag != 'li') continue;
        yield node.tag == 'ol' ? '${ordinal++}. ' : _bullet;
        yield* _listMarkers(item.children ?? const []);
      }
    } else {
      yield* _listMarkers(children);
    }
  }
}

// Nocterm 0.9 reads listBullet once per list item, in document order.
// Supply the parsed markers in that order, restarting on a width-driven
// reparse. MarkdownText still renders the original source and all inline styles.
class _ListMarkerStyle extends MarkdownStyleSheet {
  final List<String> markers;
  int _next = 0;

  _ListMarkerStyle(MarkdownStyleSheet base, this.markers)
    : super(
        h1Style: base.h1Style,
        h2Style: base.h2Style,
        h3Style: base.h3Style,
        h4Style: base.h4Style,
        h5Style: base.h5Style,
        h6Style: base.h6Style,
        paragraphStyle: base.paragraphStyle,
        boldStyle: base.boldStyle,
        italicStyle: base.italicStyle,
        strikethroughStyle: base.strikethroughStyle,
        codeStyle: base.codeStyle,
        codeBlockStyle: base.codeBlockStyle,
        blockquoteStyle: base.blockquoteStyle,
        linkStyle: base.linkStyle,
        horizontalRule: base.horizontalRule,
      );

  @override
  String get listBullet => markers[_next++ % markers.length];
}
