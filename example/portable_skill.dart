import 'dart:convert';
import 'package:flutter_agent_harness/harness.dart';

/// Replace only the skill catalog and body lookup.
class Notes implements SkillSource {
  @override
  Future<List<Json>> catalog() async => [
    {'id': 'skills:check', 'description': 'Check a note'},
  ];

  @override
  Future<SkillDocument> load(String id) async {
    if (id != 'skills:check') throw ArgumentError.value(id);
    return SkillDocument(
      'v1',
      utf8.encode(
        '---\nname: check\ndescription: Check a note\n---\nCheck the date.',
      ),
    );
  }
}

Future<void> main() async {
  final capabilities = LocalCapabilities(
    const {},
    environment: const {},
    skillSource: Notes(),
  );
  try {
    final policy = await HarnessPolicy.hosted(
      PolicyOptions(capabilities: capabilities.tools),
      'team',
    ).initialize();
    final journal = MemoryLog();
    final status = await Run(
      policy: policy,
      tools: policy.tools,
      log: journal,
      approve: (call) async => call['name'] == 'skill_activate',
      model: (messages, _) async => messages.last['role'] == 'tool'
          ? Reply.answer(messages.last['result']['instructions'] as String)
          : Reply.call('skill_activate', {'id': 'skills:check'}),
    ).execute('Check my note');
    if (status != 'completed') throw StateError(status);
    print(journal.events.last['answer']);
  } finally {
    await capabilities.close();
  }
}
