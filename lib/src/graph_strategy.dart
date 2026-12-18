part of '../graph_io.dart';

/// Folds committed decisions into the next authorized request. The same
/// transition rules validate journal replay and live model replies.
final class _Coordination {
  _Coordination(this.task, this.context) : step = task.strategy! {
    switch (step.mode) {
      case AgentStrategy.supervisor:
        actor = step.controller!;
        phase = 'assign';
      case AgentStrategy.team:
        actor = step.members.first;
        phase = 'discover';
      case AgentStrategy.swarm:
        actor = step.entry!;
        phase = 'coordinate';
      case AgentStrategy.workflow:
        throw StateError('Workflow tasks use the graph worker');
    }
  }

  final GraphTask task;
  final StrategyStep step;
  final Json context;
  late String actor, phase;
  int index = 0;
  int _candidate = 0, _hops = 0, _version = 1;
  String? _worker, _feedback, _message;
  Map<String, String>? _proposal, outputs;
  String? failure;

  List<String> get _peers =>
      _hops < step.maxHandoffs ? step.handoffs[actor] ?? const [] : const [];

  Json get data =>
      jsonDecode(
            graphJson({
              'taskRole': task.roleName,
              if (step.brief case final brief?) 'brief': brief,
              'version': _version,
              if (phase == 'assign') 'eligibleMembers': step.members,
              if (phase == 'assign' ||
                  phase == 'work' ||
                  phase == 'coordinate' ||
                  phase == 'review')
                ...context,
              if (phase == 'work' || phase == 'coordinate')
                'requiredOutputs': task.role.outputs.keys.toList()..sort(),
              if (_message != null) 'handoffMessage': _message,
              if (phase == 'coordinate') 'eligiblePeers': _peers,
              if (_feedback != null && phase == 'work')
                'reviewFeedback': _feedback,
              if (phase == 'review') 'proposal': _proposal,
            }),
          )
          as Json;

  Json get binding => bind(data);

  Json bind(Json requestData) => {
    'index': index,
    'phase': phase,
    'actor': actor,
    'input': graphDigest(utf8.encode(graphJson(requestData))),
  };

  String receiptDigest(Json binding, String runId, Json response) =>
      graphDigest(
        utf8.encode(
          graphJson({
            'task': task.id,
            'runId': runId,
            ...binding,
            'response': response,
          }),
        ),
      );

  bool replay(Json row, {required bool requireDigest}) {
    final request = binding;
    final response = row['response'];
    if (request.entries.any((entry) => row[entry.key] != entry.value) ||
        response is! Json ||
        row['runId'] is! String) {
      throw const FormatException(
        'Coordination receipt does not match its request',
      );
    }
    final hasDigest = row.containsKey('receiptDigest');
    if ((hasDigest || requireDigest) &&
        row['receiptDigest'] !=
            receiptDigest(request, row['runId'] as String, response)) {
      throw const FormatException('Coordination receipt digest differs');
    }
    apply(response);
    return hasDigest;
  }

  void apply(Json response) {
    if (outputs != null || failure != null || index >= step.maxRequests) {
      throw const FormatException('Coordination already ended');
    }

    String text(String key) {
      final value = response[key];
      if (value is! String ||
          value.trim().isEmpty ||
          utf8.encode(value).length > 4096) {
        throw const FormatException('Invalid coordination message');
      }
      return value;
    }

    Map<String, String> readOutputs() {
      final values = response['outputs'];
      if (values is! Json ||
          values.length != task.role.outputs.length ||
          values.entries.any(
            (entry) =>
                !task.role.outputs.containsKey(entry.key) ||
                entry.value is! String ||
                utf8.encode(entry.value as String).length > graphOutputLimit,
          )) {
        throw const FormatException('Invalid coordination output');
      }
      return values.cast<String, String>();
    }

    final action = response['action'];
    final prior = phase;
    switch ((prior, action)) {
      case ('assign', 'assign'):
        graphFields(response, {'action', 'member', 'instructions'});
        final member = response['member'];
        if (!step.members.contains(member)) {
          throw const FormatException('Unauthorized assignment');
        }
        _message = text('instructions');
        actor = _worker = member as String;
        phase = 'work';
      case ('discover', 'claim'):
        graphFields(response, {'action'});
        _worker = actor;
        phase = 'work';
      case ('discover', 'pass'):
        graphFields(response, {'action'});
        _candidate++;
        if (_candidate == step.members.length) {
          failure = 'unclaimed';
        } else {
          actor = step.members[_candidate];
        }
      case ('work', 'submit'):
      case ('coordinate', 'finish'):
        graphFields(response, {'action', 'outputs'});
        _proposal = readOutputs();
        if (prior == 'coordinate') {
          outputs = _proposal;
        } else {
          actor = (step.controller ?? step.reviewer)!;
          phase = 'review';
        }
      case ('review', 'approve'):
        graphFields(response, {'action'});
        outputs = _proposal;
      case ('review', 'finalize') when step.mode == AgentStrategy.supervisor:
        graphFields(response, {'action', 'version', 'outputs'});
        if (response['version'] is! int || response['version'] != _version) {
          throw const FormatException(
            'Final outputs must match the reviewed version',
          );
        }
        outputs = readOutputs();
      case ('review', 'return'):
        graphFields(response, {'action', 'feedback'});
        _feedback = text('feedback');
        if (_version == 2) {
          failure = 'reviewExhausted';
        } else {
          _version++;
          actor = _worker!;
          phase = 'work';
        }
      case ('coordinate', 'handoff'):
        graphFields(response, {'action', 'peer', 'message'});
        final peer = response['peer'];
        if (!_peers.contains(peer)) {
          throw const FormatException(
            'Unauthorized handoff or handoff limit reached',
          );
        }
        _message = text('message');
        actor = peer as String;
        _hops++;
      default:
        throw const FormatException('Invalid coordination decision');
    }
    index++;
  }
}
