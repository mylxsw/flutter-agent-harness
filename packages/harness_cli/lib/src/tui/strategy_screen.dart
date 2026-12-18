import 'dart:async';

import 'package:flutter_agent_harness/harness.dart';
import 'package:nocterm/nocterm.dart';

import 'theme.dart';

typedef StrategyAction =
    Future<Json> Function(Cancellation cancellation, bool resume);

class StrategyScreen extends StatefulComponent {
  final String heading, action;
  final Stream<Json> progress;
  final StrategyAction execute;
  final void Function(Json?) exitApp;
  final Palette palette;

  const StrategyScreen({
    required this.heading,
    required this.action,
    required this.progress,
    required this.execute,
    required this.exitApp,
    required this.palette,
  });

  @override
  State<StrategyScreen> createState() => _StrategyScreenState();
}

class _StrategyScreenState extends State<StrategyScreen> {
  final _scroll = ScrollController();
  StreamSubscription<Json>? _progress;
  Cancellation? _running;
  Json? _result;
  String? _error;
  bool get _canResume {
    if (component.action == 'status' ||
        _result?['state'] != 'incomplete' ||
        _result?['stopReason'] == 'deadline')
      return false;
    return _result?['stopReason'] == 'cancelled' ||
        (_result?['tasks'] as Json? ?? const {}).values.any(
          (task) => const {
            'cancelled',
            'interrupted',
            'failed',
            'invalidDecision',
          }.contains((task as Json)['status']),
        );
  }

  @override
  void initState() {
    super.initState();
    _progress = component.progress.listen((result) {
      if (mounted) setState(() => _result = result);
    });
  }

  @override
  void dispose() {
    _running?.cancel();
    unawaited(_progress?.cancel());
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _start() async {
    final cancellation = Cancellation();
    final resume = _canResume;
    setState(() {
      _running = cancellation;
      _error = null;
    });
    try {
      final result = await component.execute(cancellation, resume);
      if (mounted) setState(() => _result = result);
    } on Exception catch (error) {
      if (mounted) {
        setState(() {
          _error = error is FormatException
              ? error.message
              : 'The graph could not be opened or continued.';
          _result = {'state': 'error', 'reason': _error};
        });
      }
    } finally {
      if (mounted) setState(() => _running = null);
    }
  }

  bool _key(KeyboardEvent event) {
    final key = event.logicalKey;
    if (key == LogicalKey.escape ||
        event.matches(LogicalKey.keyC, ctrl: true)) {
      final active = _running;
      if (active == null) {
        component.exitApp(_result);
      } else {
        setState(active.cancel);
      }
      return true;
    }
    if (key == LogicalKey.enter && _running == null) {
      if (_result == null && _error == null || _canResume && _error == null) {
        unawaited(_start());
      } else {
        component.exitApp(_result);
      }
      return true;
    }
    if (key == LogicalKey.arrowDown || key == LogicalKey.arrowUp) {
      _scroll.jumpTo(_scroll.offset + (key == LogicalKey.arrowDown ? 1 : -1));
      return true;
    }
    return false;
  }

  @override
  Component build(BuildContext context) {
    final palette = component.palette;
    final state = _result?['state'];
    final status =
        _error ??
        (_running?.cancelled == true
            ? 'Stopping…'
            : _running != null
            ? 'Running…'
            : _result?['stopReason'] as String? ?? state as String? ?? 'Ready');
    final tasks = (_result?['tasks'] as Json? ?? const {}).entries;
    final budget = _result?['budget'] as Json?;
    final outputs = (_result?['aggregate'] as List? ?? const []).cast<Json>();
    final items = [
      if (budget != null)
        'Budget ${budget['charged']} charged · ${budget['reserved']} reserved · ${budget['limit']} limit',
      for (final entry in tasks) _task(entry.key, entry.value as Json),
      for (final output in outputs)
        '${output['task']}.${output['port']}  ${graphJson(output['value'])}',
    ];
    final hint = _running != null
        ? 'Esc / Ctrl+C stop'
        : _result == null && _error == null
        ? 'Enter ${component.action} · Esc close'
        : _canResume && _error == null
        ? 'Enter resume · Esc close · ↑↓ scroll'
        : 'Enter / Esc close · ↑↓ scroll';

    return Focusable(
      focused: true,
      onKeyEvent: _key,
      child: Padding(
        padding: const EdgeInsets.all(1),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${_result?['strategy'] ?? component.heading}  ·  $status',
              style: palette.style(
                bold: true,
                color: _error != null
                    ? palette.red
                    : state == 'completed'
                    ? palette.green
                    : palette.amber,
              ),
            ),
            Expanded(
              child: ListView.builder(
                controller: _scroll,
                itemCount: items.length,
                itemBuilder: (_, index) => Text(items[index]),
              ),
            ),
            Text(hint, style: palette.style(color: palette.dim)),
          ],
        ),
      ),
    );
  }

  String _task(String id, Json task) {
    final decisions = (task['decisions'] as List? ?? const []).cast<Json>();
    final last = decisions.lastOrNull;
    final attempt = task['attempt'];
    return '$id  ${task['strategy'] ?? task['role']}  ${task['status']}'
        '${attempt == null ? '' : '  #$attempt'}'
        '${last == null ? '' : '  ${last['actor']}: ${last['action']}'}';
  }
}
