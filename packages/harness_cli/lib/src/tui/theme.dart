import 'package:nocterm/nocterm.dart';

/// The four semantic colors from the design, plus two greys.
///
/// Amber means "in progress or waiting for you", blue marks your messages,
/// green success and red failure. With NO_COLOR every getter returns null
/// and meaning is carried by the symbols alone.
class Palette {
  final bool mono;
  const Palette(this.mono);
  Color? _c(int r, int g, int b) => mono ? null : Color.fromRGB(r, g, b);
  Color? get amber => _c(0xE8, 0xB1, 0x5A);
  Color? get blue => _c(0x6C, 0xB6, 0xFF);
  Color? get green => _c(0x7B, 0xC7, 0x7E);
  Color? get red => _c(0xF0, 0x7A, 0x7A);
  Color? get dim => _c(0x8B, 0x93, 0xA1);
  Color? get faint => _c(0x5D, 0x65, 0x73);
  Color? get bright => _c(0xF2, 0xF3, 0xF5);
  Color? get body => _c(0xD7, 0xDA, 0xE0);
  Color? get userBar => _c(0x1F, 0x24, 0x2C);
  Color? get codeBg => _c(0x26, 0x2B, 0x33);
  Color get border =>
      mono ? Colors.gray : const Color.fromRGB(0x3A, 0x41, 0x4D);

  TextStyle style({Color? color, bool bold = false, Color? background}) =>
      TextStyle(
        color: color,
        backgroundColor: background,
        fontWeight: bold ? FontWeight.bold : null,
      );

  Color? permissionMode(String permissionMode) => switch (permissionMode) {
    'default' => green,
    'bypassPermissions' => red,
    _ => amber,
  };
}
