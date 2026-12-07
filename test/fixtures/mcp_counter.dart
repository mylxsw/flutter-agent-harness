import 'dart:convert';
import 'dart:io';

Future<void> main() async {
  for (var i = 0; i < 20; i++) {
    stderr.writeln('line $i ${Platform.environment['PIN']}');
  }
  var count = 0;
  await for (final line
      in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    final msg = jsonDecode(line) as Map;
    if (!msg.containsKey('id')) continue;
    stdout.writeln(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': msg['id'],
        'result': switch (msg['method']) {
          'initialize' => {
            'protocolVersion': '2025-03-26',
            'capabilities': {'tools': {}},
          },
          'tools/call' => {'count': ++count},
          _ => {},
        },
      }),
    );
  }
}
