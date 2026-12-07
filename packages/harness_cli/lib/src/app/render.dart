import 'package:flutter_agent_harness/runtime.dart';
import 'config.dart';

class Screen {
  final Settings config;
  Screen(this.config);
  bool get color {
    if (config.flags.containsKey('--no-color')) return false;
    if (config.flags.containsKey('--color')) return true;
    final env = config.host.environment;
    if ((env['NO_COLOR'] ?? '').isNotEmpty || env['TERM'] == 'dumb')
      return false;
    return switch (config.data['ui']?['color']) {
      'always' => true,
      'never' => false,
      _ => config.host.terminal.supportsAnsi,
    };
  }

  void write(String text) {
    // Terminal control sequences in model or tool output are data.
    final clean = config
        .redact(text)
        .replaceAll(RegExp(r'[\x00-\x08\x0b-\x1f\x7f-\x9f]'), '');
    final style = switch (clean) {
      'you> ' || 'approve> ' || 'answer> ' || 'paused> ' => '1',
      _ when clean.startsWith('    +') => '32',
      _ when clean.startsWith('    -') => '31',
      _ when clean.startsWith('  !') => '1;33',
      _ when clean.startsWith('error:') => '31',
      _ when clean.startsWith('  usage:') || clean.startsWith('  用量：') => '2',
      _ when clean.startsWith('  >') || clean.startsWith('  <') => '36',
      _ => '',
    };
    config.host.terminal.write(
      style.isEmpty || !color ? clean : '\x1b[${style}m$clean\x1b[0m',
    );
  }
}

String target(Json args) {
  if (args.containsKey('executable'))
    return [args['executable'], ...args['args'] ?? []].join(' ');
  return (args['path'] ?? args['query'] ?? args['jobId'] ?? '').toString();
}

String toolResult(Json result) {
  if (result['exitCode'] != null)
    return "exited ${result['exitCode']} in ${(result['durationMs'] ?? 0) / 1000}s";
  final status = result['status'] ?? 'ok';
  if (status == 'conflict') return 'conflict: file changed since it was read';
  if (status != 'ok')
    return result['reason'] == null ? status : '$status: ${result['reason']}';
  if (result['content'] is String)
    return 'ok: ${(result['content'] as String).split('\n').length} lines';
  for (final key in ['entries', 'matches']) {
    if (result[key] is List) return 'ok: ${result[key].length} $key';
  }
  return result['path'] == null ? 'ok' : 'ok: ${result['path']}';
}
