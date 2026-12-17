part of '../orchestrator.dart';

const _teamTool = 'team_work';
const _teamReadActions = {'discover', 'accepted'};
final _teamIdentifier = RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}$');

/// Shared text work within one task session. Admissions use the task ledger's
/// exclusive writer. A member's role is taken from its live task receipt.
extension TeamWork on Orchestrator {
  /// Read the shared queue for a session authorized by the host.
  Future<List<Json>> teamStatus(String sessionId) async {
    _checkFailure();
    final states = <String, Json>{};
    for (final event in tasks.teamEvents(sessionId, _workItemWriter)) {
      if (event['item'] case final Json item) {
        states[item['id'] as String] = item;
      }
    }
    await tasks.flush();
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
    final authority = member == null
        ? env
        : _live[member.id]!.parent.environment;
    final states = <String, Json>{};
    final mail = <String, Json>{};
    final acknowledgements = <String>{};
    final processing = <String, Json>{};
    final deliveryOwners = <String, String>{};
    for (final event in tasks.teamEvents(owner, _workItemWriter)) {
      if (event['item'] case final Json row) {
        states[row['id'] as String] = row;
      } else if (event['message'] case final Json row) {
        mail[row['id'] as String] = row;
      } else if (event['deliveries'] case final Json deliveries) {
        deliveryOwners.addAll(deliveries.cast<String, String>());
      } else if (event['processing'] case final Json receipt) {
        processing[receipt['id'] as String] = receipt;
      } else {
        acknowledgements.add(event['ack'] as String);
      }
    }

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

    String roleBinding(String target) {
      final role = authority.roles[target];
      if (role == null ||
          role.tools?.contains(_teamTool) != true ||
          !authority.tools.contains(_teamTool) ||
          !_teamRoleCurrent(authority, target)) {
        throw ToolFailure('teamRoleUnavailable');
      }
      return authority._roleBinding(
        target,
        TaskWorkspaceMode.inheritReadonly.wire,
      )!;
    }

    Future<Json> commit(Json event, Json response) async {
      try {
        tasks.appendTeamEvent({'session': owner, ...event}, _workItemWriter);
        await tasks.flush();
      } catch (error, stack) {
        final failure = error is HostFailure
            ? error
            : HostFailure('teamWork', error);
        _failure ??= (failure, stack);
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

    Future<Json>? reconcile(Iterable<String> holders) {
      final revoked = <String>[];
      for (final id in holders.toSet()) {
        final old = tasks.committed(id);
        if (old != null &&
            old.owner == owner &&
            !old.state.terminal &&
            !_matchesTeamAdmission(old, authority)) {
          revoked.add(id);
        }
      }
      if (revoked.isEmpty) return null;
      // Fence every invalid lease before awaiting any completion. Reload the
      // queue afterwards because other members may have updated it meanwhile.
      for (final id in revoked) {
        _stop(id, TaskState.cancelled);
      }
      return Future.wait(revoked.map((id) => cancel(owner, id))).then((_) {
        if (revoked.any((id) => tasks.committed(id)?.state.terminal != true)) {
          throw ToolFailure('teamLeaseUnresolved');
        }
        return teamWork(scope, request);
      });
    }

    Json view(Json item, {bool available = false}) => {
      'id': item['id'],
      'prompt': item['prompt'],
      'state': available ? 'available' : item['state'],
      'version': item['version'],
      if (item['feedback'] case final String text) 'feedback': text,
      if (item['output'] case final String text) 'output': text,
    };

    if (action == 'accepted') {
      if (member != null) throw ToolFailure('teamWorkRequiresParent');
      await tasks.flush();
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
    _verifyTeamAuthority(member, authority);
    final binding = roleBinding(member.target);
    if (action == 'discover') {
      final recovered = reconcile([
        for (final item in states.values)
          if (item['state'] == 'claimed') item['holder'] as String,
        for (final delivery in deliveryOwners.entries)
          if (!acknowledgements.contains(delivery.key)) delivery.value,
      ]);
      if (recovered != null) return recovered;
      await tasks.flush();
      return {
        'items': [
          for (final item in states.values)
            if (claimable(item) ||
                (item['state'] == 'submitted' && reviewerOf(item)) ||
                (item['state'] == 'claimed' && item['holder'] == member.id))
              view(
                item,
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
      final recovered = reconcile([
        for (final row in mail.values)
          if (row['peer'] == member.target &&
              !acknowledgements.contains(row['id']))
            if (deliveryOwners[row['id']] case final String holder) holder,
      ]);
      if (recovered != null) return recovered;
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

  bool _teamRoleCurrent(TaskEnvironment authority, String target) {
    final original = authority.roles[target];
    if (original?.tools?.contains(_teamTool) != true ||
        !authority.tools.contains(_teamTool))
      return false;
    final resolve = authority.currentTeamRole;
    if (resolve == null) return true;
    try {
      final current = resolve(target);
      final allowed = original!.tools!;
      return current != null &&
          current._binding == original._binding &&
          current.tools?.length == allowed.length &&
          current.tools!.containsAll(allowed);
    } catch (_) {
      return false;
    }
  }

  bool _matchesTeamAdmission(TaskRecord receipt, TaskEnvironment authority) =>
      _teamRoleCurrent(authority, receipt.target) &&
      receipt.toJson()['roleBinding'] ==
          authority._roleBinding(
            receipt.target,
            TaskWorkspaceMode.inheritReadonly.wire,
          );

  void _verifyTeamAuthority(TaskRecord task, TaskEnvironment authority) {
    final live = _live[task.id];
    if (live == null ||
        live.token.cancelled ||
        !_matchesTeamAdmission(task, authority)) {
      _stop(task.id, TaskState.cancelled);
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
