// The renderer measures cells with this table, so column padding must too.
// ignore: implementation_imports
import 'package:nocterm/src/utils/unicode_width.dart';

/// Terminal cells occupied by [text]; CJK and other wide characters count 2.
int cells(String text) => UnicodeWidth.stringWidth(text);

/// Pads [text] with spaces to [width] cells.
String padCells(String text, int width) {
  final w = cells(text);
  return w >= width ? text : text + ' ' * (width - w);
}

/// Shortens [text] to at most [width] cells, ending with `…` when cut.
String fitCells(String text, int width) {
  if (width <= 0) return '';
  if (cells(text) <= width) return text;
  final out = StringBuffer();
  var used = 0;
  for (final rune in text.runes) {
    final ch = String.fromCharCode(rune), w = cells(ch);
    if (used + w > width - 1) break;
    out.write(ch);
    used += w;
  }
  return '$out…';
}

/// Keeps the end of a path-like value, which is usually the informative part.
String fitTail(String text, int width) {
  if (width <= 0) return '';
  if (cells(text) <= width) return text;
  final runes = text.runes.toList();
  final out = <int>[];
  var used = 0;
  for (final rune in runes.reversed) {
    final w = cells(String.fromCharCode(rune));
    if (used + w > width - 1) break;
    out.insert(0, rune);
    used += w;
  }
  return '…${String.fromCharCodes(out)}';
}

/// Wraps detail text to terminal cells without dropping its contents.
List<String> wrapCells(String text, int width) {
  final lines = <String>[];
  for (final line in text.split('\n')) {
    final current = StringBuffer();
    var used = 0;
    for (final rune in line.runes) {
      final char = String.fromCharCode(rune);
      final size = cells(char);
      if (used > 0 && used + size > width) {
        lines.add(current.toString());
        current.clear();
        used = 0;
      }
      current.write(char);
      used += size;
    }
    lines.add(current.toString());
  }
  return lines;
}
