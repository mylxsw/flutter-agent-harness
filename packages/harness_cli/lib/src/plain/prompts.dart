part of 'repl.dart';

extension _Prompts on Repl {
  void discard() {
    if (input.discardPending()) {
      line('  (discarded typed-ahead input before prompt)');
    }
  }

  Future<ApprovalDecision> approval(Json event) async {
    input.interrupt();
    discard();
    final offers = event['offers'] as List, resource = event['resource'];
    final scope = event['offeredScope'] ?? resource;
    final scopeText = switch (scope['kind']) {
      'path' => 'exact path ${scope['path']}',
      'shell' =>
        'exact shell command ${jsonEncode(scope['command'])}, cwd ${jsonEncode(scope['cwd'])}, network ${scope['network']}',
      _ =>
        'executable ${scope['resolved']}, arguments starting with ${jsonEncode(scope['argsPrefix'])}, cwd ${scope['cwd']}',
    };
    line(
      "  ! approval required\n    role      ${event['role']}\n    tool      ${event['name']}\n    target    ${jsonEncode(resource)}\n    permissions  $permissionMode",
    );
    final arguments = mcpApprovalPreview(
      event,
      redactApprovalValue,
      knownScalar: isApprovalCredentialScalar,
    );
    if (arguments != null) {
      line(
        event['name'] == 'mcp_discover'
            ? '    Process launch'
            : '    Invocation arguments',
      );
      for (final row in arguments) {
        line('      $row');
      }
    }
    line('    [y] once');
    if (offers.contains('session'))
      line('    [s] session  allow $scopeText for this session');
    if (offers.contains('workspace'))
      line(
        "    [a] always   allow $scopeText in ${event['workspace']} until revoked",
      );
    if (event['remainingEditPaths'] case final List paths) {
      line('    Other proposed files in this response:');
      for (final path in paths) {
        line('      ${jsonEncode(path)}');
      }
    }
    line('    [n] deny  [r] deny and give a reason');
    for (var i = 0; i < 3; i++) {
      if (active?.cancelled == true) return const ApprovalDecision('deny');
      write('approve> ');
      final answer = (await input.next())?.trim().toLowerCase();
      switch (answer) {
        case 'y' || 'yes':
          return const ApprovalDecision('once');
        case 's' || 'session':
          return ApprovalDecision(
            offers.contains('session') ? 'session' : 'deny',
          );
        case 'a' || 'always':
          return ApprovalDecision(
            offers.contains('workspace') ? 'workspace' : 'deny',
          );
        case 'n' || 'no' || '' || null:
          return const ApprovalDecision('deny');
        case 'r' || 'reason':
          discard();
          write('reason> ');
          final reason = await input.next();
          return ApprovalDecision(
            'deny',
            reason: reason == null ? null : config.redact(reason),
          );
        case 'd' || 'diff':
          line(event['diff'] ?? 'No diff available.');
          i--;
        default:
          line('Enter one of the offered choices.');
      }
    }
    return const ApprovalDecision('deny');
  }

  Future<Json?> question(Json q) async {
    input.interrupt();
    discard();
    line("  ? ${q['question']}");
    final opts = q['options'] as List? ?? [];
    for (final (i, opt) in opts.indexed) line("    ${i + 1}. ${opt['label']}");
    while (!exiting && active?.cancelled != true) {
      write('answer> ');
      final s = (await input.next())?.trim();
      if (s == null) return null;
      if (s == '/decline') return {'decline': true};
      if (s.isEmpty) continue;
      if (opts.isEmpty) return {'text': config.redact(s)};
      for (final (i, o) in opts.indexed) {
        if ([
          '${i + 1}',
          o['id'].toString().toLowerCase(),
          o['label'].toString().toLowerCase(),
        ].contains(s.toLowerCase()))
          return {'choice': o['id']};
      }
      line('Enter an option number, or /decline.');
    }
    return null;
  }

  Future<void> pause() async {
    final s = session!, reason = s.transcript.pause!['reason'];
    final pauseId = s.transcript.pause!['runId'];
    final limits = rows
        .where(
          (r) => r['runId'] == pauseId && r['type'] == 'constraintsDeclared',
        )
        .lastOrNull;
    if (reason == 'awaitingApproval') {
      // Asked again from scratch: nothing runs until you answer.
      line(
        '  ! this session stopped while waiting for your approval; asking again',
      );
      await turn('', resume: true);
      return;
    }
    if (reason == 'awaitingAnswer') {
      final q = questions(
        rows,
      ).where((e) => e['status'] == 'pending').firstOrNull;
      if (q != null) {
        final a = await question(q);
        if (a == null) {
          if (deferredPause) {
            line('Turn left paused.');
            return;
          }
          line('Turn left paused. Resume it later with harness --resume.');
          exiting = true;
          return;
        }
        await s.answer(
          q['questionId'],
          newId(),
          text: a['text'],
          choice: a['choice'],
          decline: a['decline'] ?? false,
        );
      }
      await turn('', resume: true);
      return;
    }
    final used = reportedUsage(pauseId).label(l);
    final phrase = switch (reason) {
      'tokenBudget' => 'token budget reached',
      'costBudget' => 'cost budget reached',
      'providerUnavailable' => 'provider unavailable',
      'contextOverflow' => 'context window is full',
      'deadline' => 'deadline passed',
      'stall' => 'the agent is repeating itself',
      _ => reason,
    };
    line(
      '  ! turn paused: $phrase\n    $used\n    ${reason == 'tokenBudget'
          ? '[t] add tokens'
          : reason == 'costBudget'
          ? '[c] add budget'
          : '[r] retry'}  [x] stop this turn',
    );
    write('paused> ');
    final answer = await input.next();
    if (answer == null) {
      if (deferredPause) {
        line('Turn left paused.');
        return;
      }
      line('Turn left paused. Resume it later with harness --resume.');
      exiting = true;
      return;
    }
    if (answer.startsWith('/')) {
      if ([
        '/exit',
        '/quit',
        '/new',
        '/resume',
      ].contains(answer.split(' ').first.toLowerCase())) {
        write('The turn is paused. Leave it paused? [y/N] ');
        if ((await input.next())?.trim().toLowerCase() != 'y') return;
      }
      await slash(answer);
      return;
    }
    final parts = answer.trim().split(RegExp(r'\s+'));
    if (answer == 'x') {
      final turn = await s.cancelPaused(newId(), onInputStatus: event);
      line('Turn cancelled.');
      if (turn != null) showTurnUsageFooter(turn);
      return;
    }
    if (reason == 'tokenBudget' && parts.first == 't') {
      final n = parts.length == 1
          ? (limits?['tokenBudget'] ?? 10000)
          : int.tryParse(parts.last);
      if (n is int && n > 0) {
        await turn('', resume: true, addTokens: n);
        return;
      }
    } else if (reason == 'costBudget' && parts.first == 'c') {
      final n = parts.length == 1
          ? ((limits?['costMicros'] ?? 0) / 1000000)
          : num.tryParse(parts.last);
      if (n is num && n.isFinite && n > 0) {
        await turn('', resume: true, addCost: micros(n));
        return;
      }
    } else if (!['tokenBudget', 'costBudget'].contains(reason) &&
        answer == 'r') {
      await turn('', resume: true);
      return;
    }
    line('Choose one of the displayed options.');
  }
}
