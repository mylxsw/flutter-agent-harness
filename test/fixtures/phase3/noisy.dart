import 'dart:io';

void main() {
  for (var i = 0; i < 20000; i++)
    stdout.write('${i.toString().padLeft(9, '0')}\n');
  for (var i = 0; i < 10; i++) stderr.write('error $i\n');
  exitCode = 3;
}
