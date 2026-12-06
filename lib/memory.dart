/// Host-only long-term memory. Bind a partition from trusted session or graph
/// state before accepting any operator arguments.
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'graph.dart';
import 'policy_host.dart';
import 'runtime.dart';
import 'session.dart';
import 'src/graph_files.dart';
import 'transcript.dart';
import 'workspace.dart';

part 'src/memory/store.dart';

final _memoryId = RegExp(r'^[0-9a-f]{32}$');
const _textLimit = 16384;

class MemoryStore {
  final Directory directory;
  const MemoryStore(this.directory);

  String get location => _canonicalLocation(directory);

  /// Resolves the durable session from its owning store. Forks have new IDs.
  MemoryHost session(
    SessionStore sessions,
    Directory workspace,
    String sessionId, {
    String role = 'coding',
  }) {
    final root = Workspace(workspace).root;
    final session = sessions.resolveId(sessionId, canonicalOnly: true);
    final rows = Session.history(session).toList();
    final recorded = Transcript.fold(rows).workspace;
    if (recorded != root || rows.first['sessionId'] != sessionId) {
      throw ToolFailure('unknownMemoryScope');
    }
    return MemoryHost._(
      this,
      root,
      {'session': sessionId},
      {'session': sessionId, 'event': rows.first['sequence']},
      role,
      role == 'coding',
      const {},
      () => true,
    );
  }

  /// For graph coordinators. The caller supplies only admitted, verified input
  /// artifacts and controls the lifetime of this worker admission.
  MemoryHost graph(
    Directory workspace, {
    required String run,
    required String task,
    required String session,
    required int attempt,
    required String role,
    required String roleRevision,
    required bool writable,
    required Map<String, (GraphArtifact, String)> admitted,
    required bool Function() active,
  }) {
    if (!_memoryId.hasMatch(run) ||
        !_memoryId.hasMatch(session) ||
        attempt < 1) {
      throw ToolFailure('unknownMemoryScope');
    }
    graphId(task);
    for (final (artifact, content) in admitted.values) {
      final bytes = utf8.encode(content);
      if (artifact.run != run ||
          artifact.task == task ||
          artifact.length != bytes.length ||
          artifact.digest != graphDigest(bytes)) {
        throw ToolFailure('invalidMemoryArtifact');
      }
    }
    return MemoryHost._(
      this,
      Workspace(workspace).root,
      {'graph': run, 'task': task},
      {'session': session, 'attempt': attempt},
      role,
      writable,
      Map.unmodifiable(admitted),
      active,
      roleRevision: roleRevision,
    );
  }
}

/// A maintenance scheduler holds only this one-partition capability.
class MemoryMaintenance {
  final Future<void> Function() _compact;
  MemoryMaintenance._(this._compact);

  Future<void> compact() => _compact();
}

/// Transient request presented to the approving operator.
class MemoryApproval {
  final Json metadata, arguments;
  MemoryApproval._(Json metadata, this.arguments)
    : metadata = Map.unmodifiable(metadata);
}

/// The operation surface exposed to a worker. The coordinator retains the
/// policy, approver, workspace and maintenance capability.
final class WorkerMemory {
  final MemoryHost _host;
  final MemoryPolicy _policy;
  final Future<bool> Function(MemoryApproval)? _approve;

  WorkerMemory(
    MemoryHost host,
    HarnessPolicy policy, {
    Future<bool> Function(MemoryApproval)? approve,
  }) : _host = host,
       _policy = MemoryPolicy(host, policy),
       _approve = approve;

  Future<Json> invoke(String name, Json args, {String? operation}) =>
      _host.invoke(
        name,
        args,
        policy: _policy,
        operation: operation ?? newId(),
        approve: _approve,
      );
}

class MemoryHost {
  final String _location;
  final String workspace, role, roleRevision;
  final Json _identity, _source;
  final bool _writable;
  final Map<String, (GraphArtifact, String)> _admitted;
  final bool Function() _active;

  MemoryHost._(
    MemoryStore store,
    this.workspace,
    this._identity,
    this._source,
    this.role,
    this._writable,
    this._admitted,
    this._active, {
    this.roleRevision = '1',
  }) : _location = store.location;

  late final String _partition = digest({'workspace': workspace, ..._identity});
  late final Json resource = Map.unmodifiable({
    'kind': 'memory',
    'partition': _partition,
  });

  static const _fields = <String, Map<String, String>>{
    'memory_remember': {'text': 'string'},
    'memory_recall': {'query': 'string'},
    'memory_correct': {'id': 'string', 'revision': 'integer', 'text': 'string'},
    'memory_forget': {'id': 'string', 'revision': 'integer'},
    'memory_replay': {'id': 'string', 'revision': 'integer'},
    'memory_import': {'alias': 'string'},
    'memory_derive': {'id': 'string', 'revision': 'integer', 'text': 'string'},
  };

  static bool _write(String name) =>
      name != 'memory_recall' && name != 'memory_replay';

  /// Returns native Tool descriptors. Execution still requires invoke(), which
  /// binds approval and dispatch to this host's resource and current role.
  late final Map<String, Tool> tools = Map.unmodifiable({
    for (final entry in _fields.entries)
      entry.key: Tool(
        (_) => throw ToolFailure('memoryHostRequired'),
        start: (args, context) async {
          if (context is! _MemoryCall || !identical(context.host, this)) {
            throw ToolFailure('memoryHostRequired');
          }
          return _transaction(
            this,
            (state) => state.apply(this, entry.key, args, context.operation),
            authorize: context.revalidate,
          );
        },
        meta: ToolMeta(
          entry.key,
          '1.0.0',
          _write(entry.key) ? SideEffect.write : SideEffect.read,
          resourceKind: 'memory',
          visibility: ToolVisibility.host,
          idempotent: true,
        ),
        schema: {
          'type': 'object',
          'properties': {
            for (final field in entry.value.entries)
              field.key: {'type': field.value},
          },
          'required': entry.value.keys.toList(),
          'additionalProperties': false,
        },
      ),
  });

  /// The approver can inspect the exact transient arguments. The policy
  /// execution hook receives an independent metadata-only envelope.
  /// Revalidate after any asynchronous approval before touching the store.
  Future<Json> invoke(
    String name,
    Json arguments, {
    required PolicyGate policy,
    required String operation,
    Future<bool> Function(MemoryApproval)? approve,
  }) async {
    final tool = tools[name];
    if (tool == null || !_memoryId.hasMatch(operation)) {
      throw ToolFailure('invalidMemoryOperation');
    }
    final args = Map<String, dynamic>.unmodifiable(arguments);
    _validate(name, args);
    _checkAuthority(policy, name);
    final proposal = _decision(policy, name, tool, args);
    final artifact = name == 'memory_import' ? _admitted[args['alias']] : null;
    if (name == 'memory_import' && artifact == null) {
      throw ToolFailure('memoryArtifactNotAdmitted');
    }
    final audit = {'toolCallId': operation, 'name': name, 'resource': resource};
    if ((_write(name) || proposal['verdict'] == 'ask') &&
        await approve?.call(
              MemoryApproval._(
                audit,
                artifact == null
                    ? args
                    : Map.unmodifiable({
                        ...args,
                        'artifact': Map.unmodifiable(artifact.$1.record),
                        'text': artifact.$2,
                      }),
              ),
            ) !=
            true) {
      throw ToolFailure('memoryDenied');
    }
    await policy.beforeExecution(Map.unmodifiable(audit));
    _checkAuthority(policy, name);
    final execution = _decision(policy, name, tool, args);
    if (digest(proposal) != digest(execution)) {
      throw ToolFailure('staleMemoryApproval');
    }

    return tool.start!(
      args,
      _MemoryCall(this, operation, () {
        _checkAuthority(policy, name);
        if (digest(_decision(policy, name, tool, args)) != digest(execution)) {
          throw ToolFailure('staleMemoryApproval');
        }
      }),
    );
  }

  void _checkAuthority(PolicyGate policy, String name) {
    if (!_active() || policy.role != role || _write(name) && !_writable) {
      throw ToolFailure('memoryDenied');
    }
  }

  Json _decision(PolicyGate policy, String name, Tool tool, Json args) {
    // The gate needs an input binding, never the user's text or search query.
    final decision = policy.decision(name, tool, {
      for (final field in ['id', 'revision', 'alias'])
        if (args.containsKey(field)) field: args[field],
    });
    if (decision['resource'] is! Json ||
        digest(decision['resource'] as Json) != digest(resource) ||
        !{'allow', 'ask'}.contains(decision['verdict'])) {
      throw ToolFailure('memoryDenied');
    }
    return decision;
  }

  /// The coordinator may issue this handle to a maintenance job. It contains
  /// no operation dispatcher and cannot return content or publish artifacts.
  MemoryMaintenance maintenance({required PolicyGate policy}) {
    const name = 'memory_maintain';
    final tool = Tool(
      (_) => throw ToolFailure('memoryHostRequired'),
      meta: const ToolMeta(
        name,
        '1.0.0',
        SideEffect.write,
        resourceKind: 'memory',
        visibility: ToolVisibility.host,
      ),
    );
    void authorize() {
      if (!_writable || policy.role != role) throw ToolFailure('memoryDenied');
      // The trusted scheduler requesting this handle supplies the authorization
      // for compaction. A policy deny always overrides its mandate.
      _decision(policy, name, tool, const {});
    }

    if (!_active()) throw ToolFailure('memoryDenied');
    authorize();
    return MemoryMaintenance._(() async {
      authorize();
      await policy.beforeExecution({'name': name, 'resource': resource});
      await _transaction<void>(
        this,
        (state) => state.invalidateDerivatives(),
        authorize: authorize,
      );
    });
  }
}

class _MemoryCall extends ToolContext {
  final MemoryHost host;
  final String operation;
  final void Function() revalidate;

  _MemoryCall(this.host, this.operation, this.revalidate)
    : super(Cancellation(), (_, _) {}, host.resource);
}

void _validate(String name, Json args) {
  final fields = MemoryHost._fields[name]!;
  if (args.length != fields.length ||
      !fields.entries.every((field) {
        final value = args[field.key];
        if (field.value == 'integer') return value is int && value > 0;
        if (value is! String || value.trim().isEmpty) return false;
        return switch (field.key) {
          'id' => _memoryId.hasMatch(value),
          'alias' => RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$').hasMatch(value),
          _ => utf8.encode(value).length <= _textLimit,
        };
      })) {
    throw ToolFailure('invalidMemoryArguments');
  }
}

/// Reuses the harness tier, role, deny rules and rule revisions with an
/// explicit memory resource. Memory approvals are operation-local.
class MemoryPolicy extends HarnessPolicy {
  MemoryPolicy(MemoryHost host, HarnessPolicy base)
    : _host = host,
      _base = base,
      super(
        base.options,
        base.workspace,
        base.commands,
        base.rules,
        host.tools,
        base.grants,
        base.record,
        check: base.beforeExecution,
      ) {
    if (base.workspace.root != host.workspace || base.role != host.role) {
      throw ToolFailure('memoryDenied');
    }
  }

  final MemoryHost _host;
  final HarnessPolicy _base;

  @override
  String get tier => _base.tier;

  @override
  set tier(String value) => _base.tier = value;

  @override
  int get tighteningRevision => _base.tighteningRevision;

  @override
  Json resource(String name, Json args) => _host.resource;

  @override
  List<String> offers(Json decision) => ['once'];
}
