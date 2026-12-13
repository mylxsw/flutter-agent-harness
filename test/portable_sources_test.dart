import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter_agent_harness/harness.dart';
import 'package:test/test.dart';
import '../example/portable.dart' show ExampleStore;

class Skills implements SkillSource {
  String version = '1';
  var loads = 0;
  final bytes = utf8.encode(
    '---\nname: help\ndescription: Example\n---\nInstructions',
  );
  @override
  Future<List<Json>> catalog() async => [
    {'id': 'skills:help', 'description': 'Example'},
  ];
  @override
  Future<SkillDocument> load(String id) async {
    loads++;
    return SkillDocument(version, bytes);
  }
}

void main() {
  test('metadata only discovery, pinned bytes and changed approval', () async {
    final skills = Skills(), sessions = Sessions(ExampleStore());
    final settings = <String, dynamic>{
      'trustedSkills': {'help': sha256.convert(skills.bytes).toString()},
      'mcp': {
        'echo': {'url': 'https://example.invalid/mcp'},
      },
    };
    final caps = await LocalCapabilities.load(
      () async => settings,
      skills: skills,
    );
    addTearDown(caps.close);
    final session = DurableSession.stored(
      sessions.session(await sessions.create()),
    );
    addTearDown(session.close);
    var approvals = 0;
    Future<Json> call(String name, Json args) async {
      await session.submit(
        newId(),
        'test',
        (h, _) async => h.last['role'] == 'tool'
            ? Reply.answer('ok')
            : Reply.call(name, args),
        (_) async {
          approvals++;
          skills.version = '2';
          return true;
        },
        policy: PolicyOptions(
          permissionMode: 'acceptEdits',
          capabilities: caps.tools,
        ),
      );
      return (await session.read()).events.lastWhere(
        (e) => e['type'] == 'toolFinished',
      )['result'];
    }

    final catalog = await call('capability_discover', {});
    expect(catalog['skills'].single['id'], 'skills:help');
    expect(catalog['mcp'].single['id'], 'mcp:echo');
    expect(skills.loads, 0);
    const args = {'id': 'skills:help'};
    expect((await call('skill_activate', args))['trust'], 'trusted');
    expect(approvals, 0);
    settings.remove('trustedSkills');
    final stale = await call('skill_activate', args);
    expect(stale['status'], 'denied');
    expect(approvals, 1);
  });
  test(
    'host supplies model, instructions and project memory asynchronously',
    () async {
      final profile = await ModelProfile.load(
        () async => {'model': 'fixture'},
        instructions: () async => 'intro',
        projectMemory: () async => 'context',
      );
      expect(
        profile.instructions,
        'intro\n\nProject memory from MEMORY.md:\n\ncontext',
      );
    },
  );
}
