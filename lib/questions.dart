import 'dart:io';
import 'runtime.dart';

DateTime wallClock() => DateTime.now().toUtc().add(
  Duration(
    seconds:
        int.tryParse(Platform.environment['HARNESS_TEST_CLOCK_OFFSET'] ?? '') ??
        0,
  ),
);
final askUser = Tool(
  (_) => throw StateError('Question needs a host'),
  meta: const ToolMeta(
    'ask_user',
    '1.0.0',
    SideEffect.read,
    resourceKind: 'question',
  ),
  schema: {
    'type': 'object',
    'properties': {
      'question': {'type': 'string'},
      'options': {
        'type': 'array',
        'items': {
          'type': 'object',
          'properties': {
            'id': {'type': 'string'},
            'label': {'type': 'string'},
          },
          'required': ['id', 'label'],
        },
      },
      'allowFreeText': {'type': 'boolean'},
      'multiSelect': {'type': 'boolean'},
      'timeoutMs': {'type': 'integer'},
    },
    'required': ['question'],
  },
  validate: (args) {
    final q = args['question'],
        options = args['options'] ?? [],
        timeout = args['timeoutMs'];
    if (q is! String ||
        q.trim().isEmpty ||
        q.length > 2000 ||
        options is! List ||
        options.length > 8 ||
        timeout != null &&
            (timeout is! int || timeout < 1000 || timeout > 86400000))
      throw ToolFailure('invalidQuestion');
    final ids = <String>{};
    for (final opt in options) {
      if (opt is! Json ||
          opt['label'] is! String ||
          opt['id'] is! String ||
          !RegExp(r'^[a-z0-9_-]{1,32}$').hasMatch(opt['id']) ||
          !ids.add(opt['id']))
        throw ToolFailure('invalidOption');
    }
  },
);
Iterable<Json> questions(List<Json> rows) sync* {
  for (final q in rows.where((e) => e['type'] == 'questionAsked')) {
    final end = rows
        .where(
          (e) =>
              e['questionId'] == q['questionId'] &&
              ['questionAnswered', 'questionClosed'].contains(e['type']),
        )
        .lastOrNull;
    final expired =
        q['expiresAt'] != null &&
        !DateTime.parse(q['expiresAt']).isAfter(wallClock());
    yield {
      ...q,
      'status':
          end?['answer']?['status'] ??
          end?['reason'] ??
          (expired ? 'expired' : 'pending'),
      if (end?['answer'] != null) 'answer': end!['answer'],
    };
  }
}
