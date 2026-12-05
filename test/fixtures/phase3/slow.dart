import 'dart:async';
import 'dart:io';

void main() async {
  final child = await Process.start(Platform.resolvedExecutable, [
    'slow_child.dart',
  ]);
  File('pids.txt').writeAsStringSync('$pid ${child.pid}\n');
  Timer.periodic(
    const Duration(milliseconds: 200),
    (t) => print('tick ${t.tick}'),
  );
}
