import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/harness.dart';
import 'package:harness_cli/src/app/config.dart';
import 'package:harness_cli/src/app/host.dart';
import 'package:harness_cli/src/app/providers.dart';
import 'package:harness_cli/src/app/strategy_model.dart';
import 'package:test/test.dart';

import 'support/cli_terminal.dart';

class _Clients extends ClientFactory {
  int factories = 0;
  final _Model model = _Model();
  void Function()? onBuild;

  @override
  ModelClient build(
    Json profile,
    Map<String, String> env, {
    required String apiKey,
  }) {
    factories++;
    onBuild?.call();
    return model;
  }
}

class _Model implements ModelClient {
  int calls = 0;
  @override
  String get adapter => 'deadline-test';

  @override
  Stream<ModelDelta> stream(
    List<Json> history,
    Map<String, Json> schemas,
    Cancellation cancel,
  ) async* {
    calls++;
    throw StateError('Unexpected provider request');
  }
}

void main() {
  for (final boundary in ['authorization', 'factory', 'dispatch']) {
    test('CLI model deadline during $boundary', () async {
      final root = Directory.systemTemp.createTempSync(
        'strategy-model-deadline-',
      );
      addTearDown(() => root.deleteSync(recursive: true));
      final config = File('${root.path}/config.json')
        ..writeAsStringSync(
          jsonEncode({
            'schemaVersion': 2,
            'defaultModel': 'fixture/primary',
            'connections': {
              'fixture': {
                'protocol': providers.keys.first,
                'baseUrl': 'http://127.0.0.1:1/v1',
                'noAuth': true,
                'discovery': 'off',
                'stream': false,
              },
            },
            'subagentRoles': {
              'lead': {
                'model': 'fixture/primary',
                'instructions': 'Lead',
                'tools': [],
              },
            },
          }),
        );
      final clients = _Clients();
      final authority = graphStrategyAuthority(
        Settings(
          HarnessHost(
            TestTerminal([]),
            Platform.operatingSystem,
            {},
            root,
            clients: clients,
          ),
          {'--config': config.path, '--store': root.path},
        ),
      );
      final deadline = DateTime.now().add(const Duration(milliseconds: 200));
      void crossDeadline() {
        final remaining = deadline.difference(DateTime.now());
        expect(remaining, greaterThan(Duration.zero));
        sleep(remaining + const Duration(milliseconds: 10));
      }

      if (boundary == 'factory') clients.onBuild = crossDeadline;
      var reads = 0;
      final request = StrategyRequest(
        task: 'step',
        actor: 'lead',
        phase: 'assign',
        mode: AgentStrategy.supervisor,
        data: {
          'eligibleMembers': ['worker'],
        },
        cancellation: Cancellation(),
        deadline: deadline,
        refreshAuthority: () {
          reads++;
          if (boundary == 'authorization' && reads == 1 ||
              boundary == 'dispatch' && reads == 2)
            crossDeadline();
        },
      );
      await expectLater(
        authority.execute(request),
        throwsA(
          isA<ToolFailure>().having(
            (error) => error.reason,
            'reason',
            'deadline',
          ),
        ),
      );
      expect(clients.factories, boundary == 'authorization' ? 0 : 1);
      expect(clients.model.calls, 0);
    });
  }
}
