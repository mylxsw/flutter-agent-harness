import 'dart:io';

import 'package:flutter_agent_harness/credential_redaction.dart';
import 'package:flutter_agent_harness/local_capabilities.dart';
import 'package:flutter_agent_harness/policy_host.dart';
import 'package:flutter_agent_harness/runtime.dart';
import 'package:flutter_agent_harness/workspace.dart';

import 'config.dart';
import 'workspace_capabilities.dart';

/// Both terminal entry points use the same registry and trust decisions.
Future<void> mcpCommand(
  Settings config,
  String workspace,
  List<String> words,
  void Function(String) output, {
  LocalCapabilities? capabilities,
}) async {
  final l = config.lang;
  void line(String value) => output(config.redact(value));
  final usage = l(
    'mcp list | add NAME URL|COMMAND [ARG ...] | test NAME | remove NAME | trust NAME FINGERPRINT',
    'mcp list 查看服务 | add 名称 URL或命令 [参数 ...] | test 名称 | remove 名称 | trust 名称 指纹',
  );
  privateMcpFile(config, workspace);
  final project = projectMcpServers(workspace);
  final effective =
      workspaceCapabilities(config.data, workspace)['mcp'] as Json;
  final global = config.data['mcpServers'] as Json? ?? {};
  final local = config.data['capabilities']?[workspace] as Json? ?? {};
  final name = words.length > 1 ? words[1] : '';
  if (words.length > 1 && !RegExp(r'^[a-z0-9][a-z0-9_-]{0,47}$').hasMatch(name))
    throw FormatException(usage);
  switch (words) {
    case [] || ['list']:
      if (project.isEmpty && effective.isEmpty)
        line(l('No MCP servers configured.', '尚未配置 MCP 服务。'));
      for (final id in {...project.keys, ...effective.keys}.toList()..sort()) {
        if (!RegExp(r'^[a-z0-9][a-z0-9_-]{0,47}$').hasMatch(id)) continue;
        final pinned = project.containsKey(id)
            ? mcpFingerprint(id, project[id])
            : null;
        if (pinned != null && local['mcpTrust']?[id] != pinned) {
          line('$id  ${l("project requires trust", "项目配置需要信任")}  $pinned');
        }
        if (effective.containsKey(id)) line('$id  ${l("configured", "已配置")}');
      }
    case ['trust', _, final fingerprint]:
      if (!validMcpSource(project[name]) ||
          fingerprint != mcpFingerprint(name, project[name])) {
        throw FormatException(
          l(
            'Project fingerprint changed or invalid. Run mcp list.',
            '项目指纹已变更或无效。请运行 mcp list。',
          ),
        );
      }
      final workspaces =
          config.data.putIfAbsent('capabilities', () => <String, dynamic>{})
              as Json;
      final scope =
          workspaces.putIfAbsent(workspace, () => <String, dynamic>{}) as Json;
      (scope.putIfAbsent('mcpTrust', () => <String, dynamic>{}) as Json)[name] =
          fingerprint;
      config.save();
      line(l('Trusted $name for this workspace.', '已在当前工作区信任 $name。'));
    case ['add', _, final target, ...final args]:
      if (global.containsKey(name))
        throw FormatException(l('Server already exists.', '服务已存在。'));
      final variable = config.flags['--key-env'];
      if (variable != null && !goodVariable(variable))
        throw FormatException(usage);
      final isHttp =
          target.startsWith('http://') || target.startsWith('https://');
      final entry = <String, dynamic>{
        if (isHttp) 'url': target else ...{'command': target, 'args': args},
        if (variable != null) 'secretEnv': [variable],
        if (variable != null && isHttp)
          'headers': {'Authorization': 'Bearer \${$variable}'},
      };
      if (!validMcpSource(entry) ||
          isHttp && args.isNotEmpty ||
          [target, ...args].any(
            (arg) =>
                isCredentialText(arg) ||
                isCredentialName(arg.split('=').first) ||
                config.redact(arg) != arg ||
                variable != null &&
                    config.host.environment[variable]?.isNotEmpty == true &&
                    arg.contains(config.host.environment[variable]!),
          )) {
        throw FormatException(
          l(
            'Invalid server. Pass credentials by environment reference.',
            '服务配置无效。请通过环境变量引用凭证。',
          ),
        );
      }
      config.data['mcpServers'] = {...global, name: entry};
      config.save();
      line(l('Added $name.', '已添加 $name。'));
    case ['remove', _]:
      if (!global.containsKey(name))
        throw FormatException(l('Unknown user server.', '用户配置中没有此服务。'));
      config.data['mcpServers'] = Json.from(global)..remove(name);
      config.save();
      line(l('Removed $name.', '已移除 $name。'));
    case ['test', _]:
      if (!effective.containsKey(name))
        throw FormatException(
          l(
            'Server is missing or requires trust. Run mcp list.',
            '未找到服务或需要信任。请运行 mcp list。',
          ),
        );
      final sources =
          capabilities ?? workspaceLocalCapabilities(config, workspace);
      try {
        final count = await probeMcp(
          config,
          workspace,
          name,
          sources,
          operatorApproved: true,
        );
        line(l('$name connected ($count tools).', '$name 已连接（$count 个工具）。'));
      } finally {
        if (capabilities == null) await sources.close();
      }
    default:
      throw FormatException(usage);
  }
}

/// Lists tools after policy allows discovery or the operator explicitly asks
/// to test this named source. A null result means discovery needs approval.
Future<int?> probeMcp(
  Settings config,
  String workspace,
  String name,
  LocalCapabilities sources, {
  String permissionMode = 'default',
  bool operatorApproved = false,
}) async {
  final cancellation = Cancellation();
  try {
    final gate = createPolicy(
      PolicyOptions(
        permissionMode: permissionMode,
        capabilities: sources.tools,
        block: Set<String>.from(config.data['policy']?['block'] ?? []),
      ),
      Workspace(Directory(workspace)),
      config.store,
      config.store,
      [],
      (_) {},
    );
    final tool = gate.tools['mcp_discover']!;
    final args = {'id': 'mcp:$name'};
    final decision = gate.decision('mcp_discover', tool, args);
    switch (decision['verdict']) {
      case 'allow':
        break;
      case 'ask':
        if (!operatorApproved) return null;
      default:
        throw ToolFailure('mcpSourceDenied');
    }
    final result = await tool.start!(
      args,
      ToolContext(cancellation, (_, _) {}, decision['resource'], 5000, (
        workspace: workspace,
        role: gate.role,
        sessionId: 'operator',
        runId: 'test',
        toolCallId: 'discover',
      )),
    );
    return (result['tools'] as List).length;
  } finally {
    cancellation.cancel();
  }
}
