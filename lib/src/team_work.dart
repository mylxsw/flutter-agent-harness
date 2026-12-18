part of '../orchestrator.dart';

const _teamTool = 'team_work';
const _teamReadActions = {'discover', 'accepted'};
final _teamIdentifier = RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}$');

final class _TeamAuthority {
  _TeamAuthority(this.load, {required this.retired});
  final Map<String, String> Function() load;
  bool retired;
  final token = Object();

  static Map<String, String> Function() snapshot(
    TaskEnvironment environment,
    Iterable<TaskRole> Function()? refresh,
  ) {
    final enabled = environment.tools.contains(_teamTool);
    final tools = {
      if (enabled) _teamTool,
      if (environment.workspace.isNotEmpty)
        for (final name in const ['read_file', 'list_dir'])
          if (environment.tools.contains(name)) name,
    };
    if (refresh == null) {
      final pinned = {
        if (enabled)
          for (final role in environment.roles.values)
            if (role.tools?.contains(_teamTool) == true)
              role.target: environment._roleBinding(
                role.target,
                TaskWorkspaceMode.inheritReadonly.wire,
              )!,
      };
      return () => pinned;
    }
    return _liveBindings(enabled, tools, refresh);
  }

  // Keep the role loader and capability names only. No TaskEnvironment,
  // model factory, policy, view or session callbacks belong in this entry.
  static Map<String, String> Function() _liveBindings(
    bool enabled,
    Set<String> tools,
    Iterable<TaskRole> Function() refresh,
  ) => () {
    final roles = TaskEnvironment._roleTargets(refresh());
    return {
      if (enabled)
        for (final role in roles.values)
          if (role.tools?.contains(_teamTool) == true)
            role.target: digest({
              'role': role._binding,
              'tools': tools.intersection(role.tools!).toList()..sort(),
            }),
    };
  };
}

/// Shared text work within one task session. Admissions use the task ledger's
/// exclusive writer. A member's role is taken from its live task receipt.
extension TeamWork on Orchestrator {
  /// Install the current authority for a session from trusted host code.
  /// Replace the snapshot when the host changes configuration. A live loader
  /// may return a fresh registration set or throw if authority is unavailable.
  /// The returned release callback retires this installation. If tasks are
  /// still active, the last one releases it after committing its terminal row.
  void Function() setTeamAuthority(
    String sessionId,
    TaskEnvironment environment, {
    Iterable<TaskRole> Function()? currentRoles,
  }) {
    final enabled = environment.tools.contains(_teamTool);
    final authority = _TeamAuthority(
      _TeamAuthority.snapshot(environment, currentRoles),
      retired: !enabled,
    );
    _teamAuthorities[sessionId] = authority;
    _pruneTeamAuthority(sessionId);
    final token = authority.token;
    return () {
      final current = _teamAuthorities[sessionId];
      if (current?.token != token) return;
      current!.retired = true;
      _pruneTeamAuthority(sessionId);
    };
  }

  void _pruneTeamAuthority(String owner) {
    if (_teamAuthorities[owner]?.retired != true) return;
    if (_live.entries.any(
      (entry) =>
          entry.value.parent.sessionId == owner &&
          tasks.lookup(entry.key)?.teamMember == true,
    ))
      return;
    _teamAuthorities.remove(owner);
  }

  /// Fence revoked admissions independently of member tools. A terminal
  /// receipt still has to commit before a lease can be reassigned.
  void reconcileTeamAuthority(String sessionId) {
    _checkFailure();
    final admissions = [
      for (final entry in _live.entries)
        if (entry.value.parent.sessionId == sessionId)
          if (tasks.lookup(entry.key) case final TaskRecord task
              when task.teamMember)
            task,
    ];
    if (admissions.isEmpty) return;
    final bindings = _currentTeamBindings(sessionId);
    for (final task in admissions) {
      if (!_matchesTeamAdmission(task, bindings)) {
        _stop(task.id, TaskState.cancelled);
      }
    }
  }

  /// Read the committed queue for a session authorized by the host.
  Future<List<Json>> teamStatus(String sessionId) async {
    _checkFailure();
    final states = tasks
        .teamState(sessionId, _workItemWriter, committed: true)
        .items;
    return [
      for (final item in states.values)
        {
          'id': item['id'],
          'state':
              item['state'] == 'claimed' &&
                  tasks.committed(item['holder'] as String)?.state.terminal ==
                      true
              ? 'available'
              : item['state'],
          'version': item['version'],
          if (item['state'] == 'approved') 'output': item['output'],
        },
    ];
  }

  Future<Json> teamWork(TaskScope scope, Json request) async {
    _checkFailure();
    if (_closing != null) throw ToolFailure('taskEngineClosing');
    final env = scope.environment;
    final action = request['action'];
    if (env.permissionMode == 'plan' && !_teamReadActions.contains(action)) {
      throw ToolFailure('taskReadOnlyParent');
    }
    if (!env.tools.contains(_teamTool)) throw ToolFailure('teamWorkDisabled');
    if (env.deadline?.isAfter(DateTime.now()) == false) {
      throw ToolFailure('deadline');
    }
    if (scope.budget.ledger?.exhausted case final reason?) {
      if (!_teamReadActions.contains(action)) throw ToolFailure(reason);
    }

    final member = _teamMember(scope);
    final owner = scope.sessionId;
    final bindings = _currentTeamBindings(
      owner,
      admission: member == null && action == 'publish',
    );
    if (member != null) _verifyTeamAuthority(member, bindings: bindings);
    final state = tasks.teamState(
      owner,
      _workItemWriter,
      committed: _teamReadActions.contains(action),
    );
    final states = state.items;
    final mail = state.mail;
    final acknowledgements = state.acknowledgements;
    final processing = state.processing;
    final deliveryOwners = state.deliveryOwners;

    String field(String name, {int max = 64, bool identifier = false}) {
      final value = request[name];
      if (value is! String ||
          value.trim().isEmpty ||
          utf8.encode(value).length > max ||
          identifier && !_teamIdentifier.hasMatch(value)) {
        throw ToolFailure('invalidTeamRequest');
      }
      return Orchestrator._safeWorkItemEvidence(value, env);
    }

    String roleBinding(String target) =>
        bindings[target] ?? (throw ToolFailure('teamRoleUnavailable'));

    Future<Json> commit(Json event, Json response) async {
      try {
        tasks.appendTeamEvent({'session': owner, ...event}, _workItemWriter);
        await tasks.flush();
      } catch (error, stack) {
        final failure = error is HostFailure
            ? error
            : HostFailure('teamWork', error);
        _rememberFailure(failure, stack);
        Error.throwWithStackTrace(failure, stack);
      }
      _checkFailure();
      return response;
    }

    bool reviewerOf(Json item) =>
        member != null &&
        item['reviewer'] == member.target &&
        item['reviewerBinding'] == roleBinding(member.target);

    bool ready(Json item) => (item['dependencies'] as List).every(
      (id) => states[id]?['state'] == 'approved',
    );

    bool eligible(Json item) =>
        member != null &&
        item['reviewer'] != member.target &&
        (item['workers'] as Json)[member.target] == roleBinding(member.target);

    bool claimable(Json item) {
      if (!eligible(item) || !ready(item)) return false;
      if (item['state'] == 'open' || item['state'] == 'returned') return true;
      if (item['state'] != 'claimed') return false;
      final receipt = tasks.committed(item['holder'] as String);
      return receipt != null &&
          receipt.owner == owner &&
          receipt.state.terminal;
    }

    Json view(Json item, {bool available = false, bool includeOutput = true}) =>
        {
          'id': item['id'],
          'prompt': item['prompt'],
          'state': available ? 'available' : item['state'],
          'version': item['version'],
          if (item['feedback'] case final String text) 'feedback': text,
          if (includeOutput)
            if (item['output'] case final String text) 'output': text,
        };

    if (action == 'accepted') {
      if (member != null) throw ToolFailure('teamWorkRequiresParent');
      return {
        'accepted': [
          for (final item in states.values)
            if (item['state'] == 'approved') view(item),
        ],
      };
    }
    if (action == 'publish') {
      if (member != null) throw ToolFailure('teamWorkRequiresParent');
      final id = field('id', identifier: true);
      final prompt = field('text', max: 16384);
      final reviewer = field('reviewer');
      final workers = request['workers'];
      final dependencies = request['dependencies'] ?? const [];
      if (workers is! List ||
          workers.isEmpty ||
          workers.length > 32 ||
          workers.any((target) => target is! String || target == reviewer) ||
          dependencies is! List ||
          dependencies.length > 32 ||
          dependencies.any((id) => id is! String || !states.containsKey(id))) {
        throw ToolFailure('invalidTeamWorkItem');
      }
      final spec = {
        'id': id,
        'prompt': prompt,
        'reviewer': reviewer,
        'reviewerBinding': roleBinding(reviewer),
        'workers': {
          for (final target in workers.cast<String>())
            target: roleBinding(target),
        },
        'dependencies': dependencies,
      };
      final key = digest(spec);
      if (states[id] case final previous?) {
        if (previous['spec'] != key) throw ToolFailure('teamItemConflict');
        await tasks.flush();
        return view(previous);
      }
      if (states.length >= 1024) throw ToolFailure('teamItemLimit');
      final item = {...spec, 'spec': key, 'state': 'open', 'version': 0};
      return commit({'item': item}, view(item));
    }

    if (member == null) throw ToolFailure('teamWorkRequiresMember');
    final binding = roleBinding(member.target);
    if (action == 'discover') {
      return {
        'items': [
          for (final item in states.values)
            if (claimable(item) ||
                (item['state'] == 'submitted' && reviewerOf(item)) ||
                (item['state'] == 'claimed' && item['holder'] == member.id))
              view(
                item,
                includeOutput: false,
                available:
                    item['state'] == 'claimed' &&
                    claimable(item) &&
                    item['holder'] != member.id,
              ),
        ],
      };
    }
    if (action == 'send') {
      final peer = field('peer');
      if (peer == member.target) throw ToolFailure('teamPeerRequired');
      final peerBinding = roleBinding(peer);
      final key = field('key', identifier: true);
      final id = digest({'sender': binding, 'key': key});
      final message = {
        'id': id,
        'sender': member.target,
        'senderTaskId': member.id,
        'peer': peer,
        'peerBinding': peerBinding,
        'text': field('text', max: 4096),
      };
      if (mail[id] case final previous?) {
        if (previous['peerBinding'] != peerBinding ||
            previous['text'] != message['text']) {
          throw ToolFailure('teamMessageConflict');
        }
        await tasks.flush();
        return {'messageId': id};
      }
      if (mail.length >= 4096) throw ToolFailure('teamMessageLimit');
      return commit({'message': message}, {'messageId': id});
    }
    bool addressed(Json row) =>
        row['peer'] == member.target && row['peerBinding'] == binding;
    if (action == 'inbox') {
      final messages = <Json>[];
      final deliveries = <String, String>{};
      for (final row in mail.values) {
        final id = row['id'] as String;
        if (!addressed(row) || acknowledgements.contains(id)) continue;
        final holder = deliveryOwners[id];
        if (holder != member.id) {
          if (holder != null &&
              tasks.committed(holder)?.state.terminal != true) {
            continue;
          }
          deliveries[id] = member.id;
        }
        messages.add({
          'id': id,
          'sender': row['sender'],
          'senderTaskId': row['senderTaskId'],
          'text': row['text'],
          if (processing[id] case final Json receipt) 'processing': receipt,
        });
        if (messages.length == 32) break;
      }
      final response = {'messages': messages};
      if (deliveries.isNotEmpty) {
        return commit({'deliveries': deliveries}, response);
      }
      await tasks.flush();
      return response;
    }
    if (action == 'process') {
      final id = field('id', identifier: true);
      final row = mail[id];
      if (row == null ||
          !addressed(row) ||
          deliveryOwners[id] != member.id ||
          acknowledgements.contains(id)) {
        throw ToolFailure('unknownTeamMessage');
      }
      if (processing[id] case final Json receipt) {
        await tasks.flush();
        return {'processing': Map<String, dynamic>.of(receipt)};
      }
      final receipt = {
        'id': id,
        'taskId': member.id,
        'output': field('text', max: 16384),
      };
      return commit({'processing': receipt}, {'processing': receipt});
    }
    if (action == 'ack') {
      final id = field('id', identifier: true);
      final row = mail[id];
      if (row == null || !addressed(row) || deliveryOwners[id] != member.id) {
        throw ToolFailure('unknownTeamMessage');
      }
      final response = {'acknowledged': id};
      if (acknowledgements.contains(id)) {
        await tasks.flush();
        return response;
      }
      return commit({'ack': id}, response);
    }

    final item = states[field('id', identifier: true)];
    if (item == null) throw ToolFailure('unknownTeamItem');
    if (action == 'claim') {
      if (item['state'] == 'claimed' && item['holder'] == member.id) {
        await tasks.flush();
        return view(item);
      }
      if (!claimable(item)) throw ToolFailure('teamItemUnavailable');
      if (states.values.any(
        (other) => other['holder'] == member.id && other['state'] == 'claimed',
      )) {
        throw ToolFailure('teamMemberBusy');
      }
      final updated = {
        ...item,
        'state': 'claimed',
        'holder': member.id,
        'version': (item['version'] as int) + 1,
      }..remove('output');
      return commit({'item': updated}, view(updated));
    }

    String reviewDigest(Json submission) => digest({
      'id': submission['id'],
      'version': submission['version'],
      'holder': submission['holder'],
      'output': submission['output'],
    });

    if (action == 'inspect') {
      if (!reviewerOf(item) ||
          item['holder'] == member.id ||
          item['state'] != 'submitted') {
        throw ToolFailure('teamReviewUnavailable');
      }
      // Read only committed evidence. The receipt lives with this task, and
      // must be obtained again if the task is restarted.
      final committed = tasks
          .teamState(owner, _workItemWriter, committed: true)
          .items[item['id']];
      final hash = reviewDigest(item);
      if (committed == null ||
          committed['state'] != 'submitted' ||
          reviewDigest(committed) != hash) {
        throw ToolFailure('teamReviewUnavailable');
      }
      final receipt = newId();
      _live[member.id]!.reviewEvidence[item['id'] as String] = (
        digest: hash,
        receipt: receipt,
      );
      return {...view(committed), 'receipt': receipt};
    }

    if (request['version'] is! int || item['version'] != request['version']) {
      throw ToolFailure('staleTeamVersion');
    }
    if (action == 'submit') {
      if (item['holder'] != member.id || !eligible(item)) {
        throw ToolFailure('teamClaimRequired');
      }
      final text = field('text', max: 16384);
      if (item['state'] == 'submitted' && item['output'] == text) {
        await tasks.flush();
        return view(item);
      }
      if (item['state'] != 'claimed') throw ToolFailure('teamClaimRequired');
      final updated = {...item, 'state': 'submitted', 'output': text};
      return commit({'item': updated}, view(updated));
    }
    if (action == 'approve' || action == 'return') {
      if (!reviewerOf(item) || item['holder'] == member.id) {
        throw ToolFailure('teamIndependentReviewerRequired');
      }
      if (item['state'] != 'submitted')
        throw ToolFailure('teamReviewUnavailable');
      final evidence = _live[member.id]!.reviewEvidence[item['id']];
      if (evidence == null ||
          evidence.receipt != request['receipt'] ||
          evidence.digest != reviewDigest(item)) {
        throw ToolFailure('teamReviewEvidenceRequired');
      }
      final reworked = item.containsKey('feedback');
      final updated = {
        ...item,
        'state': action == 'approve'
            ? 'approved'
            : reworked
            ? 'exhausted'
            : 'returned',
        'reviewTaskId': member.id,
        if (action == 'return') 'feedback': field('text', max: 4096),
      };
      return commit({'item': updated}, view(updated));
    }
    throw ToolFailure('invalidTeamAction');
  }

  Map<String, String> _currentTeamBindings(
    String owner, {
    bool admission = false,
  }) {
    final source = _teamAuthorities[owner];
    if (source == null) throw ToolFailure('teamAuthorityUnavailable');
    if (admission && source.retired) throw ToolFailure('teamAuthorityRetired');
    try {
      return source.load();
    } catch (_) {
      throw ToolFailure('teamAuthorityUnavailable');
    }
  }

  bool _matchesTeamAdmission(
    TaskRecord receipt,
    Map<String, String> bindings,
  ) =>
      bindings[receipt.target] != null &&
      receipt.toJson()['roleBinding'] == bindings[receipt.target];

  void _verifyTeamAuthority(TaskRecord task, {Map<String, String>? bindings}) {
    _checkFailure();
    if (_live[task.id]?.token.cancelled != false ||
        !_matchesTeamAdmission(
          task,
          bindings ?? _currentTeamBindings(task.owner),
        )) {
      throw ToolFailure('teamMemberRevoked');
    }
  }

  TaskRecord? _teamMember(TaskScope scope) {
    final id = scope.parentTaskId;
    if (id == null) return null;
    final receipt = tasks.committed(id);
    final live = _live[id];
    if (receipt == null ||
        live == null ||
        !receipt.teamMember ||
        receipt.target != live.request.target ||
        receipt.toJson()['roleBinding'] !=
            live.parent.environment._roleBinding(
              live.request.target,
              live.request.workspaceMode.wire,
            ) ||
        receipt.owner != scope.sessionId ||
        receipt.toJson()['childRunId'] != scope.runId ||
        receipt.parentTaskId != null ||
        receipt.state != TaskState.running ||
        live.stopping != null ||
        live.token.cancelled ||
        live.request.workItem != null ||
        live.request.workspaceMode != TaskWorkspaceMode.inheritReadonly ||
        live.role?.tools?.contains(_teamTool) != true) {
      throw ToolFailure('teamMemberUnavailable');
    }
    _verifyAdmittedRole(receipt, live.parent.environment);
    _verifiedLocalTaskRoot(receipt.toJson(), live.parent.environment.workspace);
    return receipt;
  }
}
