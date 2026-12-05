import 'package:test/test.dart';
import '../example/scripted_agent.dart';

void main() {
  test(
    'a later whole-file edit cannot overwrite the rest of a ranged read',
    () async {
      final next = await scriptedAgent([
        {'role': 'user', 'text': 'inspect'},
        {
          'role': 'tool',
          'name': 'read_file',
          'result': {
            'path': 'a',
            'content': 'apple\n',
            'version': 'whole-file-version',
            'startLine': 4,
            'endLine': 4,
            'totalLines': 7,
          },
        },
        {'role': 'user', 'text': 'replace apple with pear'},
      ], {});
      expect(next.text, isNot('edit_file'));
    },
  );
}
