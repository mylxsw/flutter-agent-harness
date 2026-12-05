import 'dart:io';

void main(List<String> args) {
  if (args.length != 1) throw FormatException('Supply an output file path');
  final file = File(args.single)..createSync(exclusive: true);
  final out = file.openSync(mode: FileMode.write);
  try {
    for (var line = 1; line <= 4000; line++)
      out.writeStringSync(
        'line ${line.toString().padLeft(4, '0')} ${'a' * 56}\n',
      );
  } finally {
    out.closeSync();
  }
}
