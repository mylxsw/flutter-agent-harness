/// An authorization target resolved by the host from a registered capability.
/// Provider arguments must never supply an authority or a resolved target.
final class CapabilityResource {
  final String id, revision;
  final Set<String> roles;

  /// A canonical workspace-relative path read by this operation.
  final String? readPath;

  /// Whether this host-admitted source always requires activation consent.
  final bool requiresApproval;
  final bool trustedSkill;

  /// For a capability that starts a process, this is the command target
  /// returned by the host command resolver. It is used for policy matching
  /// and deliberately omitted from the public authorization resource.
  final Map<String, dynamic>? command;

  /// Display-safe launch details prepared by the trusted host.
  final Map<String, dynamic>? launchPreview;

  CapabilityResource(
    this.id,
    this.revision, {
    Set<String> roles = const {'coding'},
    this.readPath,
    this.requiresApproval = false,
    this.trustedSkill = false,
    Map<String, dynamic>? command,
    this.launchPreview,
  }) : roles = Set.unmodifiable(roles),
       command = command == null ? null : Map.unmodifiable(command);

  Map<String, dynamic> toJson() => {
    'kind': 'capability',
    'id': id,
    'revision': revision,
    if (trustedSkill) 'trustedSkill': true,
  };
}

/// Host identity for a single invocation. Carry it through to a native
/// handler instead of accepting equivalent fields from model arguments.
typedef CapabilityInvocation = ({
  String sessionId,
  String runId,
  String toolCallId,
  String? workspace,
  String? role,
});
