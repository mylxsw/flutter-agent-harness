import 'package:flutter_agent_harness/runtime.dart';
import 'package:harness_cli/src/app/approval_preview.dart';
import 'package:harness_cli/src/app/text_width.dart';
import 'package:test/test.dart';

void main() {
  Json request(Json payload) => {
    'name': 'mcp_invoke',
    'arguments': {'arguments': payload},
  };

  String redact(String value) =>
      value.replaceAll('configured-test-secret', 'hidden');

  test('redacts credentials anywhere in a structured argument', () {
    final preview = mcpApprovalArguments(
      request({
        'options': [
          {'display': 'list', 'private_key': 'synthetic-key'},
          'X-API-Key: synthetic-header',
        ],
        'fallback': 'contains configured-test-secret',
        'configured-test-secret': 'value under hidden key',
      }),
      redact,
    );
    expect(preview, [
      'options[0].display = "list"',
      'options[0].private_key = [redacted]',
      'options[1] = [redacted]',
      'fallback = [redacted]',
      '[redacted name] = [redacted]',
    ]);
  });

  test('escapes terminal controls and bounds depth, width and row count', () {
    final escaped = mcpApprovalArguments(
      request({'text': 'before\x1b[2J\n\u202eafter'}),
      redact,
    )!;
    expect(escaped.single, r'text = "before\u001b[2J\n\u202eafter"');
    final bounded = mcpApprovalArguments(
      request({
        'tooWide': 'x' * 150,
        'options': {
          'one': {
            'two': {
              'three': {'four': 'deep value'},
            },
          },
        },
        'last': 'last value',
      }),
      redact,
      width: 30,
      maxLines: 2,
    )!;
    expect(bounded, ['tooWide = [omitted]', '[omitted: more fields]']);
    final narrow = mcpApprovalArguments(
      request({'long_argument_name': true}),
      redact,
      width: 14,
    )!;
    expect(cells(narrow.single), lessThanOrEqualTo(14));
    expect(narrow.single, startsWith('[omitted'));
  });
}
