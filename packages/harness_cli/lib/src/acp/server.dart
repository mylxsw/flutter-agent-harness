import 'dart:async';
import 'dart:io';

import 'package:flutter_agent_harness/credential_redaction.dart';
import 'package:flutter_agent_harness/engine.dart';
import 'package:flutter_agent_harness/policy.dart';
import 'package:flutter_agent_harness/session.dart';
import 'package:path/path.dart' as p;

import '../app/config.dart';
import '../app/controller.dart';
import '../app/workspace_info.dart';
import 'prompt.dart';
import 'rpc.dart';
import 'view.dart';

final class AcpServer {
  AcpServer(this.config, this.rpc, this.diagnostic, {this.defaultWorkspace})
    : _store = SessionStore(config.store),
      _engine = HarnessEngine(
        taskDirectory: Directory(canonicalStorePath(config.store)),
      );

  final Settings config;
  final AcpRpc rpc;
  final void Function(String) diagnostic;
  final Directory? defaultWorkspace;
  final SessionStore _store;
  final HarnessEngine _engine;
  final _sessions = <String, _Session>{};
  bool _initialized = false;

  Future<void> serve(Stream<String> lines, Stream<void> interrupts) async {
    final done = Completer<void>();
    void stop() {
      if (!done.isCompleted) done.complete();
    }

    final input = lines.listen(
      (line) {
        if (!done.isCompleted) {
          rpc.accept(line, _dispatch, (error) {
            diagnostic('ACP request failed (${error.runtimeType}).\n');
          });
        }
      },
      onDone: stop,
      onError: (Object _) {
        diagnostic('ACP input could not be read.\n');
        stop();
      },
    );
    final signals = interrupts.listen((_) => stop());
    try {
      await done.future;
      for (final session in _sessions.values) {
        session.cancel?.cancel();
      }
      rpc.cancelRequests();
      await input.cancel();
      await rpc.drain();
      await Future.wait(
        _sessions.values.map((session) async {
          try {
            await session.close();
          } catch (_) {
            diagnostic('Could not close an ACP session cleanly.\n');
          }
        }),
      );
    } finally {
      try {
        await _engine.close();
      } finally {
        await signals.cancel();
      }
    }
  }

  Future<Json> _dispatch(String method, Json params) async {
    switch (method) {
      case 'initialize':
        final version = params['protocolVersion'];
        if (version is! int || version < 1) {
          throw const RpcError(
            invalidParams,
            'Expected a positive integer protocolVersion.',
          );
        }
        for (final key in ['clientCapabilities', 'clientInfo']) {
          if (params[key] != null && params[key] is! Json) {
            throw RpcError(invalidParams, 'Expected an object for $key.');
          }
        }
        _initialized = true;
        return {
          'protocolVersion': 1,
          'agentInfo': {
            'name': 'harness',
            'title': 'Harness',
            'version': harnessVersion,
          },
          'agentCapabilities': {
            'loadSession': true,
            'promptCapabilities': {
              'image': true,
              'audio': false,
              'embeddedContext': true,
            },
            'mcpCapabilities': {'http': false, 'sse': false},
            'sessionCapabilities': {'list': {}, 'close': {}},
          },
          'authMethods': [],
        };
      case 'session/new' ||
          'session/load' ||
          'session/list' ||
          'session/set_mode' ||
          'session/set_config_option' ||
          'session/close' ||
          'session/prompt' ||
          'session/cancel':
        if (!_initialized) {
          throw const RpcError(
            invalidParams,
            'Call initialize before using sessions.',
          );
        }
      default:
        throw const RpcError(-32601, 'Method not found.');
    }

    switch (method) {
      case 'session/new':
        return _open(params, load: false);
      case 'session/load':
        return _open(params, load: true);
      case 'session/list':
        return _list(params);
    }
    final id = _string(params, 'sessionId');
    final session = _sessions[id];
    if (session == null) throw _unknownSession;
    switch (method) {
      case 'session/cancel':
        session.cancel?.cancel();
        return {};
      case 'session/close':
        try {
          await session.close();
        } finally {
          if (identical(_sessions[id], session)) _sessions.remove(id);
        }
        return {};
    }
    session.requireIdle();
    switch (method) {
      case 'session/prompt':
        final (message, images) = decodePrompt(params['prompt']);
        return session.prompt(message, images);
      case 'session/set_mode':
        session.setMode(_string(params, 'modeId'));
        return {};
      case 'session/set_config_option':
        final configId = _string(params, 'configId');
        final value = _string(params, 'value');
        switch (configId) {
          case 'mode':
            session.setMode(value);
          case 'model':
            session.setModel(value);
          default:
            throw const RpcError(invalidParams, 'Unknown config option.');
        }
        return {'configOptions': session.options};
      default:
        throw const RpcError(-32601, 'Method not found.');
    }
  }

  Future<Json> _open(Json params, {required bool load}) async {
    final cwd = _workspace(_string(params, 'cwd'));
    final servers = params['mcpServers'];
    if (servers != null) {
      if (servers is! List || servers.any((server) => server is! Json)) {
        throw const RpcError(
          invalidParams,
          'Expected a list of objects for mcpServers.',
        );
      }
      if (servers.isNotEmpty) {
        diagnostic(
          'Ignoring client-supplied MCP servers. ACP uses only trusted MCP servers configured in Harness.\n',
        );
      }
    }
    Directory? directory;
    if (load) {
      final id = _string(params, 'sessionId');
      try {
        directory = _store.resolveId(id);
      } on FormatException {
        throw _unknownSession;
      } on StateError {
        throw _unknownSession;
      }
      if (Session.history(directory).first['workspace'] != cwd.path) {
        throw _unknownSession;
      }
      if (_sessions[id] case final existing?) {
        existing.requireIdle();
        existing.view.replay(existing.controller.rows);
        return existing.settings;
      }
    }

    final AgentController controller;
    try {
      controller = AgentController(config, cwd, engine: _engine);
    } on FormatException {
      throw const RpcError(-32000, 'Could not configure the workspace.');
    }
    final view = AcpAgentView(controller, rpc, diagnostic);
    controller.view = view;
    try {
      try {
        controller.initialize(banner: false, sessionNotices: false);
        if (controller.client == null) {
          throw RpcError(
            -32000,
            view.redact(controller.catalog.keyRequired(controller.using)),
          );
        }
      } on FormatException {
        throw RpcError(
          -32000,
          configuredModelSpec(config) == null
              ? 'No model configured. Run harness init or pass --model.'
              : 'Could not configure the selected model. Check the Harness configuration.',
        );
      }
      final durable = directory == null
          ? controller.ensure()
          : controller.bind(directory);
      final session = _Session(controller, view);
      final response = session.settings;
      if (load) view.replay(durable.transcript.events);
      _sessions[view.sessionId] = session;
      return {if (!load) 'sessionId': view.sessionId, ...response};
    } catch (_) {
      await controller.close();
      rethrow;
    }
  }

  Json _list(Json params) {
    final cursor = params['cursor'];
    if (cursor != null && cursor != '') {
      throw const RpcError(invalidParams, 'Invalid session list cursor.');
    }
    final cwd = params['cwd'] == null
        ? defaultWorkspace?.path
        : _workspace(_string(params, 'cwd')).path;
    final sessions = <Json>[];
    for (final directory in _store.list()) {
      final rows = Session.history(directory);
      final workspace = rows.firstOrNull?['workspace'];
      if (workspace is! String || (cwd != null && workspace != cwd)) continue;
      final id = p.basename(directory.path);
      final view = _sessions[id]?.view;
      final firstMessage = rows
          .where((row) => row['type'] == 'runStarted')
          .map(Session.messageAt)
          .whereType<String>()
          .firstOrNull;
      final title = firstMessage == null
          ? null
          : view?.redact(firstMessage) ??
                redactCredentialText(config.redact(firstMessage));
      final modified = File(
        p.join(directory.path, 'events.jsonl'),
      ).lastModifiedSync();
      sessions.add({
        'sessionId': id,
        'cwd': config.redact(workspace),
        'title': title == null
            ? 'New session'
            : String.fromCharCodes(title.runes.take(80)),
        'updatedAt': modified.toUtc().toIso8601String(),
      });
    }
    return {'sessions': sessions};
  }
}

const _unknownSession = RpcError(
  -32002,
  'Session not found in this workspace.',
);

String _string(Json params, String key) {
  final value = params[key];
  if (value is! String || value.trim().isEmpty) {
    throw RpcError(invalidParams, 'Expected a string for $key.');
  }
  return value;
}

Directory _workspace(String path) {
  if (p.isAbsolute(path)) {
    try {
      final directory = Directory(path);
      if (directory.existsSync())
        return Directory(directory.resolveSymbolicLinksSync());
    } on FileSystemException {
      // Report the same parameter error for inaccessible directories.
    }
  }
  throw const RpcError(
    invalidParams,
    'cwd must be an absolute path to an existing directory.',
  );
}

final class _Session {
  _Session(this.controller, this.view) : model = _selectedModel(controller);

  final AgentController controller;
  final AcpAgentView view;
  String model;
  Cancellation? cancel;
  Future<Json>? _running;
  Future<void>? _closing;

  static String _selectedModel(AgentController controller) =>
      controller.profile['provider'] == 'scripted'
      ? (controller.demo ? 'scripted' : 'scripted:test')
      : controller.profile['profile'] as String? ?? controller.modelName;

  static const _modes = {
    'default': ('Default', 'Ask before file changes and commands.'),
    'acceptEdits': (
      'Accept edits',
      'Allow workspace edits and ask before commands.',
    ),
    'plan': ('Plan', 'Allow read-only tools.'),
    'bypassPermissions': ('Bypass permissions', 'Skip interactive approvals.'),
  };

  Set<String> get _models => {
    model,
    ...controller.catalog.known().where((spec) => view.redact(spec) == spec),
  };

  List<Json> get options => [
    {
      'id': 'mode',
      'type': 'select',
      'category': 'mode',
      'name': 'Permission mode',
      'description': 'Choose when Harness asks for permission.',
      'currentValue': controller.permissionMode,
      'options': [
        for (final entry in _modes.entries)
          {'value': entry.key, 'name': entry.value.$1},
      ],
    },
    {
      'id': 'model',
      'type': 'select',
      'category': 'model',
      'name': 'Model',
      'description': 'Choose the model for the next prompt.',
      'currentValue': view.redact(model),
      'options': [
        for (final spec in _models)
          {'value': view.redact(spec), 'name': view.redact(spec)},
      ],
    },
  ];

  Json get settings => {
    'modes': {
      'currentModeId': controller.permissionMode,
      'availableModes': [
        for (final mode in permissionModes)
          {
            'id': mode,
            'name': _modes[mode]!.$1,
            'description': _modes[mode]!.$2,
          },
      ],
    },
    'configOptions': options,
  };

  void requireIdle() {
    if (_closing != null) throw _unknownSession;
    if (_running != null) {
      throw const RpcError(
        invalidParams,
        'A prompt is already running in this session.',
      );
    }
  }

  void setMode(String mode) {
    if (!permissionModes.contains(mode)) {
      throw const RpcError(invalidParams, 'Unknown permission mode.');
    }
    controller.permissionMode = mode;
    view.update('current_mode_update', {'currentModeId': mode});
    _configChanged();
  }

  void setModel(String value) {
    if (!_models.contains(value) || view.redact(value) != value) {
      throw const RpcError(invalidParams, 'Unknown model option.');
    }
    if (value != model) {
      try {
        controller.select(value);
      } on FormatException {
        throw const RpcError(
          -32000,
          'Could not configure the selected model. Check its connection and API key.',
        );
      }
      model = _selectedModel(controller);
    }
    _configChanged();
  }

  void _configChanged() =>
      view.update('config_option_update', {'configOptions': options});

  Future<Json> prompt(String message, List<ImageContent> images) async {
    final token = cancel = Cancellation();
    view.start(token);
    try {
      return await (_running = _prompt(message, images, token));
    } on SessionBusy {
      throw const RpcError(
        invalidParams,
        'The session is busy in another Harness process.',
      );
    } finally {
      view.turnEnded();
      _running = null;
      cancel = null;
    }
  }

  Future<Json> _prompt(
    String message,
    List<ImageContent> images,
    Cancellation token,
  ) async {
    final outcome = await controller.turn(
      message,
      attachments: images,
      cancellation: token,
      strictLimits: true,
      pauseOnUnansweredQuestion: false,
    );
    if (token.cancelled || outcome.status == 'cancelled') {
      return {'stopReason': 'cancelled'};
    }
    final state = controller.session!.transcript;
    final finish = state.finishes[outcome.turnId];
    final reason =
        finish?['limit'] ?? finish?['reason'] ?? state.pause?['reason'];
    final events = state.events.where((row) => row['runId'] == outcome.turnId);
    final modelEnd = events
        .where((row) => row['type'] == 'modelResponded')
        .lastOrNull;
    if (reason == 'maxTurns') return {'stopReason': 'max_turn_requests'};
    if (const {
          'tokenBudget',
          'costBudget',
          'contextOverflow',
          'maxOutputTokens',
        }.contains(reason) ||
        modelEnd?['stopReason'] == 'maxOutputTokens') {
      return {'stopReason': 'max_tokens'};
    }
    if (outcome.status == 'completed') return {'stopReason': 'end_turn'};
    if (events.any(
      (row) =>
          row['type'] == 'modelAttemptFailed' &&
          (row['error']?['kind'] == 'authentication' ||
              row['error']?['httpStatus'] == 401),
    )) {
      throw const RpcError(-32000, 'The model provider rejected the API key.');
    }
    throw const RpcError(
      -32603,
      'The turn did not complete. Check the Harness diagnostics.',
    );
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    cancel?.cancel();
    try {
      await _running;
    } catch (_) {
      // The prompt request reports its own error.
    } finally {
      await controller.close();
    }
  }
}
