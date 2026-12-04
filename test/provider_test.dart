import 'dart:io';
import 'package:flutter_agent_harness/openai.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:test/test.dart';

void main() {
  test(
    'adapter preserves provider call identity and sends actual results',
    () async {
      var turns = 0;
      final model = OpenAiModel('test', (body) async {
        expect(body['tools'].single['function']['name'], 'read_file');
        if (turns++ == 0)
          return {
            'choices': [
              {
                'finish_reason': 'tool_calls',
                'message': {
                  'tool_calls': [
                    {
                      'id': 'provider-call',
                      'function': {'name': 'read_file', 'arguments': '{}'},
                    },
                  ],
                },
              },
            ],
          };
        expect(body['messages'].last['tool_call_id'], 'provider-call');
        expect(body['messages'].last['content'], contains('read content'));
        return {
          'choices': [
            {
              'finish_reason': 'stop',
              'message': {'content': 'Done'},
            },
          ],
        };
      });
      expect(
        await Run(
          model: model.call,
          log: MemoryLog(),
          tools: {
            'read_file': Tool((_) => {'text': 'read content'}),
          },
        ).execute('Read'),
        'completed',
      );
    },
  );
  test(
    'live CLI edits the sample through approved tools',
    () async {
      final dir = Directory.systemTemp.createTempSync();
      addTearDown(() => dir.deleteSync(recursive: true));
      final paths = [
        '--workspace',
        '${dir.path}/work',
        '--session',
        '${dir.path}/session',
      ];
      Future<ProcessResult> cli(List<String> args) => Process.run(
        Platform.resolvedExecutable,
        ['example/demo.dart', ...args],
      );
      expect((await cli(['init', ...paths])).exitCode, 0);
      final run = await cli([
        'run',
        ...paths,
        '--model',
        'live',
        '--provider',
        'openai',
        '--decision',
        'approve',
      ]);
      expect(run.exitCode, 0, reason: run.stdout.toString());
      expect(
        File('${dir.path}/work/note.txt').readAsStringSync(),
        'Status: ready\n',
      );
    },
    tags: 'live',
    skip: Platform.environment.containsKey('OPENAI_API_KEY')
        ? false
        : 'OPENAI_API_KEY is absent',
  );
}
