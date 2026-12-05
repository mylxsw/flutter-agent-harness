import 'dart:io';
import 'calc.dart';

void main() {
  final value = add(2, 3);
  print(value == 5 ? 'PASS' : 'FAIL: add(2, 3) = $value');
  exitCode = value == 5 ? 0 : 1;
}
